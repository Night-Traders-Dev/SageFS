/*
 * sagefs.c - SageFS Linux Kernel Filesystem Driver
 *
 * In-memory nodev filesystem. Data is kept in the VFS inode and page
 * caches; no block device is required.
 */

#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/fs.h>
#include <linux/slab.h>
#include <linux/mm.h>
#include <linux/stat.h>
#include <linux/statfs.h>
#include <linux/namei.h>
#include <linux/mount.h>
#include <linux/pagemap.h>
#include <linux/errno.h>
#include <linux/string.h>
#include <linux/init.h>
#include <linux/fs_context.h>
#include <linux/fs_parser.h>
#include <linux/mnt_idmapping.h>
#include <linux/cred.h>
#include <linux/uidgid.h>
#include <linux/math64.h>
#include <linux/spinlock.h>
#include <linux/rwsem.h>
#include <linux/highmem.h>
#include <linux/seq_file.h>
#include <linux/xattr.h>
#include <linux/falloc.h>
#include <linux/shmem_fs.h>
#include <linux/percpu_counter.h>
#include <linux/overflow.h>
#include <linux/posix_acl.h>
#include <linux/posix_acl_xattr.h>
#include <linux/iversion.h>
#include <linux/security.h>

#define SAGEFS_MAGIC 0x53414745
#define SAGEFS_NAME_MAX 255

struct sagefs_xattr {
	struct list_head list;
	char *name;
	void *value;
	size_t size;
	unsigned long blocks;
};

struct sagefs_inode_info {
	struct inode vfs_inode;
	struct list_head xattrs;
	struct mutex xattr_lock;
	struct file *backing;
#ifdef CONFIG_FS_POSIX_ACL
	struct posix_acl *acl_access;
	struct posix_acl *acl_default;
#endif
};

#define SAGEFS_SEEN_BLOCKS	BIT(0)
#define SAGEFS_SEEN_INODES	BIT(1)
#define SAGEFS_SEEN_MODE	BIT(2)
#define SAGEFS_SEEN_UID		BIT(3)
#define SAGEFS_SEEN_GID		BIT(4)
#define SAGEFS_SEEN_NOSWAP	BIT(5)

struct sagefs_sb_info {
	unsigned long max_blocks;
	unsigned long max_inodes;
	umode_t root_mode;
	kuid_t root_uid;
	kgid_t root_gid;
	bool noswap;
	unsigned int seen;
	atomic_long_t used_blocks;
	atomic_long_t used_inodes;
	struct vfsmount *backing_mnt;
	struct file *reserve;
	unsigned long reserve_blocks;
	struct rw_semaphore account_lock;
};

static void sagefs_free_xattrs(struct sagefs_inode_info *ei);
static int sagefs_charge_blocks(struct super_block *sb, unsigned long nr);
static void sagefs_update_backing_limit(struct sagefs_sb_info *sbi);
static void sagefs_uncharge_blocks(struct sagefs_sb_info *sbi,
				   unsigned long nr);

#ifdef CONFIG_FS_POSIX_ACL
static unsigned long sagefs_acl_blocks(struct posix_acl *acl)
{
	if (!acl)
		return 0;

	return DIV_ROUND_UP(struct_size(acl, a_entries, acl->a_count),
			    PAGE_SIZE);
}
#endif

static void sagefs_free_acls(struct sagefs_inode_info *ei)
{
#ifdef CONFIG_FS_POSIX_ACL
	struct super_block *sb = ei->vfs_inode.i_sb;
	unsigned long blocks;

	blocks = sagefs_acl_blocks(ei->acl_access) +
		 sagefs_acl_blocks(ei->acl_default);
	posix_acl_release(ei->acl_access);
	posix_acl_release(ei->acl_default);
	ei->acl_access = NULL;
	ei->acl_default = NULL;
	if (sb && sb->s_fs_info)
		sagefs_uncharge_blocks(sb->s_fs_info, blocks);
#else
	(void)ei;
#endif
}

static struct kmem_cache *sagefs_inode_cachep;

static const struct super_operations sagefs_super_ops;
static const struct inode_operations sagefs_dir_inode_ops;
static const struct inode_operations sagefs_file_inode_ops;
static const struct file_operations sagefs_file_ops;
static int sagefs_get_tree(struct fs_context *fc);

static struct inode *sagefs_alloc_inode(struct super_block *sb)
{
	struct sagefs_inode_info *ei;

	ei = alloc_inode_sb(sb, sagefs_inode_cachep, GFP_KERNEL);
	if (!ei)
		return NULL;

	return &ei->vfs_inode;
}

static void sagefs_destroy_inode(struct inode *inode)
{
	struct sagefs_inode_info *ei = container_of(inode, struct sagefs_inode_info, vfs_inode);
	struct super_block *sb = inode->i_sb;

	if (ei->backing) {
		fput(ei->backing);
		ei->backing = NULL;
	}
	sagefs_free_xattrs(ei);
	sagefs_free_acls(ei);
	if (sb && sb->s_fs_info)
		atomic_long_dec(&((struct sagefs_sb_info *)sb->s_fs_info)->used_inodes);
	kmem_cache_free(sagefs_inode_cachep, ei);
}

static void sagefs_inode_init_once(void *data)
{
	struct sagefs_inode_info *ei = data;

	inode_init_once(&ei->vfs_inode);
	ei->backing = NULL;
	INIT_LIST_HEAD(&ei->xattrs);
	mutex_init(&ei->xattr_lock);
#ifdef CONFIG_FS_POSIX_ACL
	ei->acl_access = NULL;
	ei->acl_default = NULL;
#endif
}

static struct sagefs_inode_info *SAGEFS_I(struct inode *inode)
{
	return container_of(inode, struct sagefs_inode_info, vfs_inode);
}

#ifdef CONFIG_FS_POSIX_ACL
static struct posix_acl *sagefs_get_inode_acl(struct inode *inode, int type,
					      bool rcu)
{
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct posix_acl *acl;

	if (rcu)
		return ERR_PTR(-ECHILD);

	mutex_lock(&ei->xattr_lock);
	switch (type) {
	case ACL_TYPE_ACCESS:
		acl = posix_acl_dup(ei->acl_access);
		break;
	case ACL_TYPE_DEFAULT:
		acl = posix_acl_dup(ei->acl_default);
		break;
	default:
		acl = ERR_PTR(-EINVAL);
		break;
	}
	mutex_unlock(&ei->xattr_lock);

	return acl;
}

static int sagefs_store_acl(struct sagefs_inode_info *ei, struct inode *inode,
			    int type, struct posix_acl *acl)
{
	struct posix_acl **slot;
	struct posix_acl *old;
	unsigned long old_blocks, new_blocks;

	slot = type == ACL_TYPE_ACCESS ? &ei->acl_access : &ei->acl_default;
	new_blocks = sagefs_acl_blocks(acl);

	mutex_lock(&ei->xattr_lock);
	old = *slot;
	old_blocks = sagefs_acl_blocks(old);
	if (new_blocks > old_blocks &&
	    sagefs_charge_blocks(inode->i_sb, new_blocks - old_blocks)) {
		mutex_unlock(&ei->xattr_lock);
		return -ENOSPC;
	}
	*slot = posix_acl_dup(acl);
	mutex_unlock(&ei->xattr_lock);

	if (new_blocks < old_blocks)
		sagefs_uncharge_blocks(inode->i_sb->s_fs_info,
				       old_blocks - new_blocks);
	posix_acl_release(old);
	set_cached_acl(inode, type, acl);
	return 0;
}

static int sagefs_set_acl(struct mnt_idmap *idmap, struct dentry *dentry,
			  struct posix_acl *acl, int type)
{
	struct inode *inode = d_inode(dentry);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	umode_t old_mode = inode->i_mode;
	umode_t mode = inode->i_mode;
	int error;

	if (type == ACL_TYPE_DEFAULT) {
		if (!S_ISDIR(inode->i_mode))
			return acl ? -EACCES : 0;
	} else if (type == ACL_TYPE_ACCESS) {
		if (acl) {
			error = posix_acl_update_mode(idmap, inode, &mode, &acl);
			if (error)
				return error;
		}
	} else {
		return -EINVAL;
	}

	if (type == ACL_TYPE_ACCESS && mode != inode->i_mode)
		inode->i_mode = mode;
	error = sagefs_store_acl(ei, inode, type, acl);
	if (error) {
		if (type == ACL_TYPE_ACCESS)
			inode->i_mode = old_mode;
		return error;
	}
	inode_set_ctime_current(inode);
	if (IS_I_VERSION(inode))
		inode_inc_iversion(inode);

	return 0;
}
#endif

static void sagefs_sync_size_locked(struct inode *inode)
{
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	loff_t size;

	if (!ei->backing)
		return;

	size = i_size_read(ei->backing->f_inode);
	if (size != i_size_read(inode))
		i_size_write(inode, size);
}

static void sagefs_sync_size(struct inode *inode)
{
	inode_lock(inode);
	sagefs_sync_size_locked(inode);
	inode_unlock(inode);
}

static void sagefs_evict_inode(struct inode *inode)
{
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct file *backing = ei->backing;

	if (backing) {
		ei->backing = NULL;
		inode->i_mapping = &inode->i_data;
	}
	truncate_inode_pages_final(&inode->i_data);
	if (backing)
		fput(backing);
	clear_inode(inode);
}

static struct sagefs_xattr *sagefs_find_xattr(struct sagefs_inode_info *ei,
					      const char *name)
{
	struct sagefs_xattr *xattr;

	list_for_each_entry(xattr, &ei->xattrs, list) {
		if (strcmp(xattr->name, name) == 0)
			return xattr;
	}

	return NULL;
}

static void sagefs_free_xattr(struct sagefs_inode_info *ei,
			      struct sagefs_xattr *xattr)
{
	struct super_block *sb = ei->vfs_inode.i_sb;
	unsigned long blocks = xattr->blocks;

	kfree(xattr->name);
	kvfree(xattr->value);
	kfree(xattr);
	if (sb && sb->s_fs_info)
		sagefs_uncharge_blocks(sb->s_fs_info, blocks);
}

static void sagefs_free_xattrs(struct sagefs_inode_info *ei)
{
	struct sagefs_xattr *xattr, *next;

	list_for_each_entry_safe(xattr, next, &ei->xattrs, list) {
		list_del(&xattr->list);
		sagefs_free_xattr(ei, xattr);
	}
}

static int sagefs_xattr_get(const struct xattr_handler *handler,
			    struct dentry *dentry, struct inode *inode,
			    const char *name, void *buffer, size_t size)
{
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_xattr *xattr;
	const char *full_name = xattr_full_name(handler, name);
	int ret;

	mutex_lock(&ei->xattr_lock);
	xattr = sagefs_find_xattr(ei, full_name);
	if (!xattr) {
		ret = -ENODATA;
	} else if (size == 0) {
		ret = xattr->size;
	} else if (size < xattr->size) {
		ret = -ERANGE;
	} else {
		memcpy(buffer, xattr->value, xattr->size);
		ret = xattr->size;
	}
	mutex_unlock(&ei->xattr_lock);

	return ret;
}

static int sagefs_store_xattr(struct inode *inode, const char *full_name,
			      const void *value, size_t size, int flags)
{
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_xattr *xattr;
	unsigned long blocks = DIV_ROUND_UP(size + strlen(full_name) + 1 +
					    sizeof(struct sagefs_xattr),
					    PAGE_SIZE);
	void *copy = NULL;
	int ret = 0;

	if (size > XATTR_SIZE_MAX)
		return -E2BIG;

	if (value) {
		copy = kvmalloc(size, GFP_KERNEL);
		if (!copy)
			return -ENOMEM;
		memcpy(copy, value, size);
	}

	mutex_lock(&ei->xattr_lock);
	xattr = sagefs_find_xattr(ei, full_name);
	if (!value) {
		if (!xattr) {
			ret = -ENODATA;
		} else {
			list_del(&xattr->list);
			sagefs_free_xattr(ei, xattr);
		}
	} else if (xattr && (flags & XATTR_CREATE)) {
		ret = -EEXIST;
	} else if (!xattr && (flags & XATTR_REPLACE)) {
		ret = -ENODATA;
	} else if (xattr) {
		unsigned long old_blocks = xattr->blocks;

		if (blocks > old_blocks &&
		    sagefs_charge_blocks(inode->i_sb, blocks - old_blocks)) {
			ret = -ENOSPC;
		} else {
			kvfree(xattr->value);
			xattr->value = copy;
			xattr->size = size;
			xattr->blocks = blocks;
			copy = NULL;
			if (blocks < old_blocks)
				sagefs_uncharge_blocks(inode->i_sb->s_fs_info,
						       old_blocks - blocks);
		}
	} else {
		xattr = kzalloc(sizeof(*xattr), GFP_KERNEL);
		if (!xattr) {
			ret = -ENOMEM;
		} else {
			xattr->name = kstrdup(full_name, GFP_KERNEL);
			if (!xattr->name) {
				kfree(xattr);
				ret = -ENOMEM;
			} else if (sagefs_charge_blocks(inode->i_sb, blocks)) {
				kfree(xattr->name);
				kfree(xattr);
				ret = -ENOSPC;
			} else {
				xattr->value = copy;
				xattr->size = size;
				xattr->blocks = blocks;
				list_add(&xattr->list, &ei->xattrs);
				copy = NULL;
			}
		}
	}
	mutex_unlock(&ei->xattr_lock);

	if (!ret) {
		inode_set_ctime_current(inode);
		if (IS_I_VERSION(inode))
			inode_inc_iversion(inode);
	}
	kvfree(copy);
	return ret;
}

static int sagefs_xattr_set(const struct xattr_handler *handler,
			    struct mnt_idmap *idmap, struct dentry *dentry,
			    struct inode *inode, const char *name,
			    const void *value, size_t size, int flags)
{
	return sagefs_store_xattr(inode, xattr_full_name(handler, name),
				  value, size, flags);
}

static int sagefs_initxattrs(struct inode *inode,
			     const struct xattr *xattr_array, void *fs_data)
{
	const struct xattr *xattr;
	int error;

	(void)fs_data;
	for (xattr = xattr_array; xattr->name; xattr++) {
		error = sagefs_store_xattr(inode, xattr->name, xattr->value,
					   xattr->value_len, 0);
		if (error)
			return error;
	}

	return 0;
}

static int sagefs_init_security(struct inode *inode, struct inode *dir,
				const struct qstr *qstr)
{
	int error;

	error = security_inode_init_security(inode, dir, qstr,
					     sagefs_initxattrs, NULL);
	return error == -EOPNOTSUPP ? 0 : error;
}

static ssize_t sagefs_listxattr(struct dentry *dentry, char *buffer,
				size_t size)
{
	struct sagefs_inode_info *ei = SAGEFS_I(d_inode(dentry));
	struct sagefs_xattr *xattr;
	size_t total = 0;
	size_t used = 0;

	mutex_lock(&ei->xattr_lock);
	list_for_each_entry(xattr, &ei->xattrs, list)
		total += strlen(xattr->name) + 1;
#ifdef CONFIG_FS_POSIX_ACL
	if (ei->acl_access)
		total += sizeof(XATTR_NAME_POSIX_ACL_ACCESS);
	if (ei->acl_default)
		total += sizeof(XATTR_NAME_POSIX_ACL_DEFAULT);
#endif

	if (size == 0) {
		mutex_unlock(&ei->xattr_lock);
		return total;
	}
	if (size < total) {
		mutex_unlock(&ei->xattr_lock);
		return -ERANGE;
	}

	list_for_each_entry(xattr, &ei->xattrs, list) {
		size_t len = strlen(xattr->name) + 1;

		memcpy(buffer + used, xattr->name, len);
		used += len;
	}
#ifdef CONFIG_FS_POSIX_ACL
	if (ei->acl_access) {
		size_t len = sizeof(XATTR_NAME_POSIX_ACL_ACCESS);

		memcpy(buffer + used, XATTR_NAME_POSIX_ACL_ACCESS, len);
		used += len;
	}
	if (ei->acl_default) {
		size_t len = sizeof(XATTR_NAME_POSIX_ACL_DEFAULT);

		memcpy(buffer + used, XATTR_NAME_POSIX_ACL_DEFAULT, len);
		used += len;
	}
#endif
	mutex_unlock(&ei->xattr_lock);

	return used;
}

static const struct xattr_handler sagefs_user_xattr_handler = {
	.prefix = XATTR_USER_PREFIX,
	.get = sagefs_xattr_get,
	.set = sagefs_xattr_set,
};

static const struct xattr_handler sagefs_trusted_xattr_handler = {
	.prefix = XATTR_TRUSTED_PREFIX,
	.get = sagefs_xattr_get,
	.set = sagefs_xattr_set,
};

static const struct xattr_handler sagefs_security_xattr_handler = {
	.prefix = XATTR_SECURITY_PREFIX,
	.get = sagefs_xattr_get,
	.set = sagefs_xattr_set,
};

static const struct xattr_handler * const sagefs_xattr_handlers[] = {
	&sagefs_user_xattr_handler,
	&sagefs_trusted_xattr_handler,
	&sagefs_security_xattr_handler,
	NULL,
};

static void sagefs_update_backing_limit(struct sagefs_sb_info *sbi)
{
	struct shmem_sb_info *backing_sbi;
	unsigned long limit;

	if (!sbi->backing_mnt)
		return;

	backing_sbi = sbi->backing_mnt->mnt_sb->s_fs_info;
	if (!sbi->max_blocks) {
		limit = 0;
	} else {
		unsigned long nonbacked =
			(unsigned long)atomic_long_read(&sbi->used_blocks);

		if (nonbacked >= sbi->max_blocks)
			limit = sbi->reserve_blocks ? sbi->reserve_blocks : 1;
		else
			limit = sbi->max_blocks - nonbacked +
				sbi->reserve_blocks;
	}

	raw_spin_lock(&backing_sbi->stat_lock);
	backing_sbi->max_blocks = limit;
	raw_spin_unlock(&backing_sbi->stat_lock);
}

static void sagefs_uncharge_blocks(struct sagefs_sb_info *sbi,
				   unsigned long nr)
{
	if (!sbi || !nr)
		return;

	down_read(&sbi->account_lock);
	atomic_long_sub(nr, &sbi->used_blocks);
	sagefs_update_backing_limit(sbi);
	up_read(&sbi->account_lock);
}

static int sagefs_charge_blocks(struct super_block *sb, unsigned long nr)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;
	long used;

	down_write(&sbi->account_lock);
	used = atomic_long_add_return(nr, &sbi->used_blocks);
	if (sbi->max_blocks && (unsigned long)used > sbi->max_blocks) {
		atomic_long_sub(nr, &sbi->used_blocks);
		up_write(&sbi->account_lock);
		return -ENOSPC;
	}
	if (sbi->max_blocks && sbi->backing_mnt) {
		struct shmem_sb_info *backing_sbi =
			sbi->backing_mnt->mnt_sb->s_fs_info;
		unsigned long backing_used =
			(unsigned long)percpu_counter_sum_positive(
				&backing_sbi->used_blocks);
		unsigned long data_used = backing_used > sbi->reserve_blocks ?
			backing_used - sbi->reserve_blocks : 0;

		if ((unsigned long)used > sbi->max_blocks ||
		    data_used > sbi->max_blocks - (unsigned long)used) {
			atomic_long_sub(nr, &sbi->used_blocks);
			up_write(&sbi->account_lock);
			return -ENOSPC;
		}
	}
	sagefs_update_backing_limit(sbi);
	up_write(&sbi->account_lock);

	return 0;
}

static int sagefs_read_folio(struct file *file, struct folio *folio)
{
	struct inode *inode = folio->mapping->host;
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;

	if (!folio_test_uptodate(folio)) {
		if (!folio_test_private(folio)) {
			if (sagefs_charge_blocks(inode->i_sb, 1)) {
				generic_error_remove_folio(folio->mapping, folio);
				folio_unlock(folio);
				return -ENOSPC;
			}
			folio->private = sbi;
			folio_set_private(folio);
		}

		folio_zero_range(folio, 0, folio_size(folio));
		flush_dcache_folio(folio);
		folio_mark_uptodate(folio);
	}

	folio_unlock(folio);
	return 0;
}

static int sagefs_write_begin(const struct kiocb *iocb,
			      struct address_space *mapping,
			      loff_t pos, unsigned len,
			      struct folio **foliop, void **fsdata)
{
	struct inode *inode = mapping->host;
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	int ret;

	ret = simple_write_begin(iocb, mapping, pos, len, foliop, fsdata);
	if (ret)
		return ret;

	if (!folio_test_uptodate(*foliop) &&
	    !folio_test_private(*foliop)) {
		if (sagefs_charge_blocks(inode->i_sb, 1)) {
			generic_error_remove_folio(mapping, *foliop);
			folio_unlock(*foliop);
			folio_put(*foliop);
			return -ENOSPC;
		}
		(*foliop)->private = sbi;
		folio_set_private(*foliop);
	}

	return 0;
}

static int sagefs_write_end(const struct kiocb *iocb,
			    struct address_space *mapping,
			    loff_t pos, unsigned len, unsigned copied,
			    struct folio *folio, void *fsdata)
{
	struct inode *inode = folio->mapping->host;
	loff_t last_pos = pos + copied;

	if (!folio_test_uptodate(folio)) {
		if (copied < len) {
			size_t from = offset_in_folio(folio, pos);

			folio_zero_range(folio, from + copied, len - copied);
		}
		folio_mark_uptodate(folio);
	}

	if (last_pos > inode->i_size)
		i_size_write(inode, last_pos);

	folio_mark_dirty(folio);
	folio_unlock(folio);
	folio_put(folio);

	return copied;
}

static void sagefs_free_folio(struct folio *folio)
{
	struct sagefs_sb_info *sbi;

	if (!folio_test_private(folio))
		return;

	sbi = folio->private;
	folio_clear_private(folio);
	folio->private = NULL;
	if (sbi)
		atomic_long_dec(&sbi->used_blocks);
}

static const struct address_space_operations sagefs_aops = {
	.read_folio	= sagefs_read_folio,
	.write_begin	= sagefs_write_begin,
	.write_end	= sagefs_write_end,
	.dirty_folio	= noop_dirty_folio,
	.free_folio	= sagefs_free_folio,
};

static int sagefs_alloc_folio(struct inode *inode, pgoff_t index)
{
	struct address_space *mapping = inode->i_mapping;
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	struct folio *folio;

	folio = __filemap_get_folio(mapping, index,
				    FGP_CREAT | FGP_LOCK | FGP_WRITE,
				    mapping_gfp_mask(mapping));
	if (IS_ERR(folio))
		return PTR_ERR(folio);

	if (!folio_test_uptodate(folio)) {
		if (!folio_test_private(folio)) {
			if (sagefs_charge_blocks(inode->i_sb, 1)) {
				generic_error_remove_folio(mapping, folio);
				folio_unlock(folio);
				folio_put(folio);
				return -ENOSPC;
			}
			folio->private = sbi;
			folio_set_private(folio);
		}

		folio_zero_range(folio, 0, folio_size(folio));
		flush_dcache_folio(folio);
		folio_mark_uptodate(folio);
	}

	folio_unlock(folio);
	folio_put(folio);
	return 0;
}

static int sagefs_getattr(struct mnt_idmap *idmap, const struct path *path,
			 struct kstat *stat, u32 request_mask,
			 unsigned int query_flags)
{
	struct inode *inode = d_inode(path->dentry);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);

	sagefs_sync_size(inode);
	generic_fillattr(idmap, request_mask, inode, stat);
	if (ei->backing) {
		stat->size = i_size_read(ei->backing->f_inode);
		stat->blocks = ei->backing->f_inode->i_blocks;
		stat->blksize = PAGE_SIZE;
	}
	return 0;
}

static int sagefs_file_setattr(struct mnt_idmap *idmap, struct dentry *dentry,
			       struct iattr *attr)
{
	struct inode *inode = d_inode(dentry);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct inode *backing_inode;
	int error;

	if (!ei->backing) {
		error = simple_setattr(idmap, dentry, attr);
	} else {
		sagefs_sync_size_locked(inode);
		error = setattr_prepare(idmap, dentry, attr);
		if (error)
			return error;

		backing_inode = ei->backing->f_inode;
		if (attr->ia_valid & ATTR_SIZE) {
			loff_t oldsize = i_size_read(backing_inode);
			loff_t newsize = attr->ia_size;

			if (newsize < oldsize) {
				loff_t holebegin = round_up(newsize, PAGE_SIZE);

				inode_lock(backing_inode);
				if (oldsize > holebegin)
					unmap_mapping_range(backing_inode->i_mapping,
							    holebegin, 0, 1);
				shmem_truncate_range(backing_inode, newsize,
						     (uoff_t)-1);
				if (oldsize > holebegin)
					unmap_mapping_range(backing_inode->i_mapping,
							    holebegin, 0, 1);
				i_size_write(backing_inode, newsize);
				inode_unlock(backing_inode);
			} else if (newsize > oldsize) {
				inode_lock(backing_inode);
				i_size_write(backing_inode, newsize);
				inode_unlock(backing_inode);
			}
		}

		setattr_copy(idmap, inode, attr);
		if (attr->ia_valid & ATTR_SIZE)
			i_size_write(inode, i_size_read(backing_inode));
		mark_inode_dirty(inode);
		error = 0;
	}

#ifdef CONFIG_FS_POSIX_ACL
	if (!error && (attr->ia_valid & ATTR_MODE))
		error = posix_acl_chmod(idmap, dentry, inode->i_mode);
#endif
	return error;
}

static int sagefs_dir_setattr(struct mnt_idmap *idmap, struct dentry *dentry,
			      struct iattr *attr)
{
	int error = simple_setattr(idmap, dentry, attr);

#ifdef CONFIG_FS_POSIX_ACL
	if (!error && (attr->ia_valid & ATTR_MODE))
		error = posix_acl_chmod(idmap, dentry, d_inode(dentry)->i_mode);
#endif
	return error;
}

static ssize_t sagefs_file_read_iter(struct kiocb *iocb, struct iov_iter *iter)
{
	struct file *file = iocb->ki_filp;
	struct inode *inode = file_inode(file);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	struct kiocb backing_iocb;
	ssize_t ret;

	if (!ei->backing)
		return generic_file_read_iter(iocb, iter);

	sagefs_sync_size(inode);
	down_read(&sbi->account_lock);
	sagefs_update_backing_limit(sbi);
	backing_iocb = *iocb;
	backing_iocb.ki_filp = ei->backing;
	ret = ei->backing->f_op->read_iter(&backing_iocb, iter);
	iocb->ki_pos = backing_iocb.ki_pos;
	up_read(&sbi->account_lock);
	file_accessed(file);
	return ret;
}

static ssize_t sagefs_file_write_iter(struct kiocb *iocb, struct iov_iter *iter)
{
	struct file *file = iocb->ki_filp;
	struct inode *inode = file_inode(file);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	struct kiocb backing_iocb;
	ssize_t ret;

	if (!ei->backing)
		return generic_file_write_iter(iocb, iter);

	inode_lock(inode);
	sagefs_sync_size_locked(inode);
	ret = file_remove_privs(file);
	if (ret)
		goto out;
	ret = file_update_time(file);
	if (ret)
		goto out;

	down_read(&sbi->account_lock);
	sagefs_update_backing_limit(sbi);
	backing_iocb = *iocb;
	backing_iocb.ki_filp = ei->backing;
	ret = ei->backing->f_op->write_iter(&backing_iocb, iter);
	iocb->ki_pos = backing_iocb.ki_pos;
	up_read(&sbi->account_lock);
	if (ret > 0)
		sagefs_sync_size_locked(inode);
out:
	inode_unlock(inode);
	return ret;
}

static vm_fault_t sagefs_fault(struct vm_fault *vmf)
{
	struct inode *inode = file_inode(vmf->vma->vm_file);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	struct page *page;

	if (!ei->backing)
		return VM_FAULT_SIGBUS;

	down_read(&sbi->account_lock);
	sagefs_update_backing_limit(sbi);
	page = shmem_read_mapping_page_gfp(ei->backing->f_mapping,
					   vmf->pgoff,
					   mapping_gfp_mask(ei->backing->f_mapping));
	up_read(&sbi->account_lock);
	if (IS_ERR(page))
		return vmf_error(PTR_ERR(page));

	lock_page(page);
	vmf->page = page;
	return VM_FAULT_LOCKED;
}

static const struct vm_operations_struct sagefs_vm_ops = {
	.fault		= sagefs_fault,
	.map_pages	= filemap_map_pages,
	.page_mkwrite	= filemap_page_mkwrite,
};

static int sagefs_mmap(struct file *file, struct vm_area_struct *vma)
{
	struct inode *inode = file_inode(file);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);

	if (!ei->backing)
		return generic_file_mmap(file, vma);

	file_accessed(file);
	vma->vm_ops = &sagefs_vm_ops;
	return 0;
}

static loff_t sagefs_llseek(struct file *file, loff_t offset, int whence)
{
	struct inode *inode = file_inode(file);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	loff_t ret;

	sagefs_sync_size(inode);
	if (ei->backing && (whence == SEEK_DATA || whence == SEEK_HOLE)) {
		ret = vfs_llseek(ei->backing, offset, whence);
		if (ret >= 0)
			ret = vfs_setpos(file, ret, MAX_LFS_FILESIZE);
		return ret;
	}
	return generic_file_llseek(file, offset, whence);
}

static ssize_t sagefs_splice_read(struct file *in, loff_t *ppos,
				  struct pipe_inode_info *pipe, size_t len,
				  unsigned int flags)
{
	struct inode *inode = file_inode(in);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	loff_t pos = *ppos;
	ssize_t ret;

	if (!ei->backing)
		return filemap_splice_read(in, ppos, pipe, len, flags);

	down_read(&sbi->account_lock);
	sagefs_update_backing_limit(sbi);
	if (!ei->backing->f_op->splice_read)
		ret = filemap_splice_read(ei->backing, &pos, pipe, len, flags);
	else
		ret = ei->backing->f_op->splice_read(ei->backing, &pos, pipe,
						     len, flags);
	up_read(&sbi->account_lock);
	*ppos = pos;
	return ret;
}

static long sagefs_fallocate(struct file *file, int mode, loff_t offset,
			     loff_t len)
{
	struct inode *inode = file_inode(file);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	loff_t end;
	pgoff_t index, last;
	int ret = 0;

	if (len <= 0 || offset < 0)
		return -EINVAL;
	if (check_add_overflow(offset, len, &end) ||
	    end > inode->i_sb->s_maxbytes)
		return -EFBIG;

	inode_lock(inode);
	sagefs_sync_size_locked(inode);

	if (ei->backing) {
		down_read(&sbi->account_lock);
		sagefs_update_backing_limit(sbi);
		switch (mode & FALLOC_FL_MODE_MASK) {
		case FALLOC_FL_PUNCH_HOLE:
		case FALLOC_FL_ALLOCATE_RANGE:
			ret = ei->backing->f_op->fallocate(ei->backing, mode,
							   offset, len);
			break;
		case FALLOC_FL_ZERO_RANGE: {
			struct inode *backing_inode = ei->backing->f_inode;
			loff_t unmap_start = round_down(offset, PAGE_SIZE);
			loff_t unmap_end = round_up(end, PAGE_SIZE);

			ret = inode_newsize_ok(inode, end);
			if (ret)
				break;

			inode_lock(backing_inode);
			if (unmap_end > unmap_start)
				unmap_mapping_range(backing_inode->i_mapping,
						    unmap_start,
						    unmap_end - unmap_start, 0);
			shmem_truncate_range(backing_inode, offset, end - 1);
			if (unmap_end > unmap_start)
				unmap_mapping_range(backing_inode->i_mapping,
						    unmap_start,
						    unmap_end - unmap_start, 0);
			if (!(mode & FALLOC_FL_KEEP_SIZE) &&
			    end > i_size_read(backing_inode)) {
				i_size_write(backing_inode, end);
				i_size_write(inode, end);
			}
			inode_unlock(backing_inode);
			break;
		}
		case FALLOC_FL_UNSHARE_RANGE:
			break;
		default:
			ret = -EOPNOTSUPP;
			break;
		}
		up_read(&sbi->account_lock);
		if (!ret)
			sagefs_sync_size_locked(inode);
		inode_unlock(inode);
		return ret;
	}

	switch (mode & FALLOC_FL_MODE_MASK) {
	case FALLOC_FL_PUNCH_HOLE:
		truncate_pagecache_range(inode, offset, end - 1);
		break;
	case FALLOC_FL_ZERO_RANGE:
		ret = inode_newsize_ok(inode, end);
		if (ret)
			break;
		if (!(mode & FALLOC_FL_KEEP_SIZE) && end > i_size_read(inode))
			i_size_write(inode, end);
		truncate_pagecache_range(inode, offset, end - 1);
		break;
	case FALLOC_FL_UNSHARE_RANGE:
		break;
	case FALLOC_FL_ALLOCATE_RANGE:
		if (!(mode & FALLOC_FL_KEEP_SIZE)) {
			ret = inode_newsize_ok(inode, end);
			if (ret)
				break;
		}
		index = offset >> PAGE_SHIFT;
		last = (end - 1) >> PAGE_SHIFT;
		for (; index <= last; index++) {
			ret = sagefs_alloc_folio(inode, index);
			if (ret)
				break;
			cond_resched();
		}
		if (!ret && !(mode & FALLOC_FL_KEEP_SIZE) &&
		    end > i_size_read(inode))
			i_size_write(inode, end);
		break;
	default:
		ret = -EOPNOTSUPP;
		break;
	}

	inode_unlock(inode);
	return ret;
}

static int sagefs_fadvise(struct file *file, loff_t offset, loff_t len,
			  int advice)
{
	struct inode *inode = file_inode(file);
	struct sagefs_inode_info *ei = SAGEFS_I(inode);
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;
	int ret;

	if (!ei->backing)
		return generic_fadvise(file, offset, len, advice);

	down_read(&sbi->account_lock);
	sagefs_update_backing_limit(sbi);
	ret = vfs_fadvise(ei->backing, offset, len, advice);
	up_read(&sbi->account_lock);
	return ret;
}

static int sagefs_charge_inode(struct super_block *sb)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;
	long used;

	down_read(&sbi->account_lock);
	if (sbi->max_inodes) {
		used = atomic_long_add_return(1, &sbi->used_inodes);
		if ((unsigned long)used > sbi->max_inodes) {
			atomic_long_sub(1, &sbi->used_inodes);
			up_read(&sbi->account_lock);
			return -ENOSPC;
		}
	} else {
		atomic_long_inc(&sbi->used_inodes);
	}
	up_read(&sbi->account_lock);

	return 0;
}

static void sagefs_uncharge_inode(struct super_block *sb)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;

	if (!sbi)
		return;

	down_read(&sbi->account_lock);
	atomic_long_dec(&sbi->used_inodes);
	up_read(&sbi->account_lock);
}

static struct inode *sagefs_get_inode(struct super_block *sb,
				      struct inode *dir,
				      umode_t mode, dev_t dev, int *errp)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;
	struct sagefs_inode_info *ei;
	struct inode *inode;
	struct file *backing = NULL;
	umode_t inode_mode = mode;
#ifdef CONFIG_FS_POSIX_ACL
	struct posix_acl *acl = NULL;
	struct posix_acl *default_acl = NULL;
#endif
	int err;

	err = sagefs_charge_inode(sb);
	if (err) {
		*errp = err;
		return NULL;
	}

#ifdef CONFIG_FS_POSIX_ACL
	if (dir) {
		err = posix_acl_create(dir, &inode_mode, &default_acl, &acl);
		if (err) {
			sagefs_uncharge_inode(sb);
			*errp = err;
			return NULL;
		}
	}
#endif

	inode = new_inode(sb);
	if (!inode) {
		sagefs_uncharge_inode(sb);
		*errp = -ENOMEM;
#ifdef CONFIG_FS_POSIX_ACL
		posix_acl_release(acl);
		posix_acl_release(default_acl);
#endif
		return NULL;
	}

	*errp = 0;
	ei = SAGEFS_I(inode);
	ei->backing = NULL;

	inode->i_ino = get_next_ino();
	inode_init_owner(&nop_mnt_idmap, inode, dir, inode_mode);
	simple_inode_init_ts(inode);

	if ((inode_mode & S_IFMT) == S_IFREG && sbi->backing_mnt) {
		backing = shmem_file_setup_with_mnt(sbi->backing_mnt,
						    "sagefs", 0, mk_vma_flags());
		if (IS_ERR(backing)) {
			err = PTR_ERR(backing);
			iput(inode);
			*errp = err;
#ifdef CONFIG_FS_POSIX_ACL
			posix_acl_release(acl);
			posix_acl_release(default_acl);
#endif
			return NULL;
		}
		ei->backing = backing;
		inode->i_mapping = backing->f_inode->i_mapping;
	} else {
		inode->i_mapping->a_ops = &sagefs_aops;
		mapping_set_gfp_mask(inode->i_mapping, GFP_HIGHUSER);
		mapping_set_unevictable(inode->i_mapping);
	}

	switch (inode_mode & S_IFMT) {
	case S_IFREG:
		inode->i_op = &sagefs_file_inode_ops;
		inode->i_fop = &sagefs_file_ops;
		break;
	case S_IFDIR:
		inode->i_op = &sagefs_dir_inode_ops;
		inode->i_fop = &simple_dir_operations;
		inc_nlink(inode);
		break;
	case S_IFLNK:
		inode->i_op = &page_symlink_inode_operations;
		inode_nohighmem(inode);
		break;
	default:
		init_special_inode(inode, inode_mode, dev);
		break;
	}

#ifdef CONFIG_FS_POSIX_ACL
	if (acl) {
		err = sagefs_store_acl(ei, inode, ACL_TYPE_ACCESS, acl);
		posix_acl_release(acl);
		if (err) {
			posix_acl_release(default_acl);
			iput(inode);
			*errp = err;
			return NULL;
		}
	}
	if (default_acl) {
		err = sagefs_store_acl(ei, inode, ACL_TYPE_DEFAULT, default_acl);
		posix_acl_release(default_acl);
		if (err) {
			iput(inode);
			*errp = err;
			return NULL;
		}
	}
#endif

	return inode;
}

static int sagefs_mknod(struct mnt_idmap *idmap, struct inode *dir,
			struct dentry *dentry, umode_t mode, dev_t dev)
{
	int err;
	struct inode *inode = sagefs_get_inode(dir->i_sb, dir, mode, dev, &err);

	if (!inode)
		return err;

	err = sagefs_init_security(inode, dir, &dentry->d_name);
	if (err) {
		iput(inode);
		return err;
	}

	d_make_persistent(dentry, inode);
	inode_set_mtime_to_ts(dir, inode_set_ctime_current(dir));
	return 0;
}

static int sagefs_create(struct mnt_idmap *idmap, struct inode *dir,
			 struct dentry *dentry, umode_t mode, bool excl)
{
	return sagefs_mknod(idmap, dir, dentry, mode | S_IFREG, 0);
}

static struct dentry *sagefs_mkdir(struct mnt_idmap *idmap, struct inode *dir,
				   struct dentry *dentry, umode_t mode)
{
	int ret = sagefs_mknod(idmap, dir, dentry, mode | S_IFDIR, 0);

	if (!ret)
		inc_nlink(dir);

	return ERR_PTR(ret);
}

static int sagefs_symlink(struct mnt_idmap *idmap, struct inode *dir,
			  struct dentry *dentry, const char *symname)
{
	struct inode *inode;
	int error;

	inode = sagefs_get_inode(dir->i_sb, dir, S_IFLNK | S_IRWXUGO, 0,
				 &error);
	if (!inode)
		return error;

	error = page_symlink(inode, symname, strlen(symname) + 1);
	if (error) {
		iput(inode);
		return error;
	}

	error = sagefs_init_security(inode, dir, &dentry->d_name);
	if (error) {
		iput(inode);
		return error;
	}

	d_make_persistent(dentry, inode);
	inode_set_mtime_to_ts(dir, inode_set_ctime_current(dir));
	return 0;
}

static int sagefs_tmpfile(struct mnt_idmap *idmap, struct inode *dir,
			  struct file *file, umode_t mode)
{
	struct inode *inode;
	int error;

	inode = sagefs_get_inode(dir->i_sb, dir, mode | S_IFREG, 0, &error);
	if (!inode)
		return error;

	error = sagefs_init_security(inode, dir, NULL);
	if (error) {
		iput(inode);
		return error;
	}

	d_tmpfile(file, inode);
	return finish_open_simple(file, 0);
}

static const struct inode_operations sagefs_dir_inode_ops = {
	.create		= sagefs_create,
	.lookup		= simple_lookup,
	.link		= simple_link,
	.unlink		= simple_unlink,
	.symlink	= sagefs_symlink,
	.mkdir		= sagefs_mkdir,
	.rmdir		= simple_rmdir,
	.mknod		= sagefs_mknod,
	.rename		= simple_rename,
	.tmpfile	= sagefs_tmpfile,
	.setattr	= sagefs_dir_setattr,
	.getattr	= sagefs_getattr,
	.listxattr	= sagefs_listxattr,
#ifdef CONFIG_FS_POSIX_ACL
	.get_inode_acl	= sagefs_get_inode_acl,
	.set_acl	= sagefs_set_acl,
#endif
};

static const struct inode_operations sagefs_file_inode_ops = {
	.setattr	= sagefs_file_setattr,
	.getattr	= sagefs_getattr,
	.listxattr	= sagefs_listxattr,
#ifdef CONFIG_FS_POSIX_ACL
	.get_inode_acl	= sagefs_get_inode_acl,
	.set_acl	= sagefs_set_acl,
#endif
};

static const struct file_operations sagefs_file_ops = {
	.owner		= THIS_MODULE,
	.llseek		= sagefs_llseek,
	.read_iter	= sagefs_file_read_iter,
	.write_iter	= sagefs_file_write_iter,
	.mmap		= sagefs_mmap,
	.splice_read	= sagefs_splice_read,
	.splice_write	= iter_file_splice_write,
	.fallocate	= sagefs_fallocate,
	.fadvise	= sagefs_fadvise,
	.fsync		= noop_fsync,
};

static int sagefs_statfs(struct dentry *dentry, struct kstatfs *buf)
{
	struct sagefs_sb_info *sbi = dentry->d_sb->s_fs_info;
	unsigned long used_blocks =
		(unsigned long)atomic_long_read(&sbi->used_blocks);
	unsigned long used_inodes = (unsigned long)atomic_long_read(&sbi->used_inodes);

	if (sbi->backing_mnt) {
		struct shmem_sb_info *backing_sbi =
			sbi->backing_mnt->mnt_sb->s_fs_info;
		unsigned long backing_used =
			(unsigned long)percpu_counter_sum_positive(
				&backing_sbi->used_blocks);

		if (backing_used > sbi->reserve_blocks)
			used_blocks += backing_used - sbi->reserve_blocks;
	}

	buf->f_type = SAGEFS_MAGIC;
	buf->f_bsize = PAGE_SIZE;
	buf->f_frsize = PAGE_SIZE;
	buf->f_blocks = sbi->max_blocks;
	buf->f_bfree = used_blocks < sbi->max_blocks ? sbi->max_blocks - used_blocks : 0;
	buf->f_bavail = buf->f_bfree;
	buf->f_files = sbi->max_inodes;
	buf->f_ffree = sbi->max_inodes && used_inodes < sbi->max_inodes ?
		       sbi->max_inodes - used_inodes : 0;
	buf->f_namelen = SAGEFS_NAME_MAX;

	return 0;
}

static int sagefs_show_options(struct seq_file *m, struct dentry *root)
{
	struct sagefs_sb_info *sbi = root->d_sb->s_fs_info;
	u64 size;

	if (sbi->max_blocks > (unsigned long)(LLONG_MAX >> PAGE_SHIFT))
		size = LLONG_MAX;
	else
		size = (u64)sbi->max_blocks << PAGE_SHIFT;

	seq_printf(m, ",size=%llu,nr_inodes=%lu",
		   (unsigned long long)size, sbi->max_inodes);
	if (sbi->root_mode != (0777 | S_ISVTX))
		seq_printf(m, ",mode=%04o", sbi->root_mode & 07777);
	if (!uid_eq(sbi->root_uid, GLOBAL_ROOT_UID))
		seq_printf(m, ",uid=%u",
			   from_kuid_munged(&init_user_ns, sbi->root_uid));
	if (!gid_eq(sbi->root_gid, GLOBAL_ROOT_GID))
		seq_printf(m, ",gid=%u",
			   from_kgid_munged(&init_user_ns, sbi->root_gid));
	if (sbi->noswap)
		seq_puts(m, ",noswap");
	return 0;
}

static const struct super_operations sagefs_super_ops = {
	.alloc_inode	= sagefs_alloc_inode,
	.destroy_inode	= sagefs_destroy_inode,
	.evict_inode	= sagefs_evict_inode,
	.drop_inode	= inode_just_drop,
	.statfs		= sagefs_statfs,
	.show_options	= sagefs_show_options,
};

static int sagefs_init_reserve(struct sagefs_sb_info *sbi)
{
	struct file *reserve;
	char *buf;
	loff_t pos = 0;
	ssize_t written;

	reserve = shmem_file_setup_with_mnt(sbi->backing_mnt, "sagefs-reserve",
					    PAGE_SIZE, mk_vma_flags());
	if (IS_ERR(reserve))
		return PTR_ERR(reserve);

	buf = kzalloc(PAGE_SIZE, GFP_KERNEL);
	if (!buf) {
		fput(reserve);
		return -ENOMEM;
	}

	written = kernel_write(reserve, buf, PAGE_SIZE, &pos);
	kfree(buf);
	if (written != PAGE_SIZE) {
		fput(reserve);
		return written < 0 ? written : -EIO;
	}

	sbi->reserve = reserve;
	sbi->reserve_blocks = 1;
	return 0;
}

static int sagefs_init_backing(struct sagefs_sb_info *sbi)
{
	struct file_system_type *type;
	struct vfsmount *mnt;
	char opts[192];
	u64 size;
	int err;

	if (!IS_ENABLED(CONFIG_SHMEM)) {
		pr_err("sagefs: CONFIG_SHMEM is required\n");
		return -ENODEV;
	}

	if (sbi->max_blocks > (unsigned long)(LLONG_MAX >> PAGE_SHIFT))
		size = LLONG_MAX;
	else
		size = (u64)sbi->max_blocks << PAGE_SHIFT;

	type = get_fs_type("tmpfs");
	if (!type) {
		pr_err("sagefs: tmpfs is required for shmem backing\n");
		return -ENODEV;
	}

	snprintf(opts, sizeof(opts),
		 "size=%llu,huge=never,mode=0755%s",
		 (unsigned long long)size,
		 sbi->noswap ? ",noswap" : "");
	mnt = vfs_kern_mount(type, 0, "sagefs", opts);
	if (type->owner)
		module_put(type->owner);
	if (IS_ERR(mnt)) {
		pr_err("sagefs: failed to create tmpfs backing: %ld\n",
		       PTR_ERR(mnt));
		return PTR_ERR(mnt);
	}

	sbi->backing_mnt = mnt;
	err = sagefs_init_reserve(sbi);
	if (err) {
		pr_err("sagefs: failed to reserve backing block: %d\n", err);
		return err;
	}
	sagefs_update_backing_limit(sbi);

	return 0;
}

static int sagefs_fill_super(struct super_block *sb, struct fs_context *fc)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;
	struct inode *root;
	int err;

	if (!sbi)
		return -ENOMEM;

	err = sagefs_init_backing(sbi);
	if (err)
		return err;

	sb->s_maxbytes		= MAX_LFS_FILESIZE;
	sb->s_blocksize		= PAGE_SIZE;
	sb->s_blocksize_bits	= PAGE_SHIFT;
	sb->s_magic		= SAGEFS_MAGIC;
#ifdef CONFIG_FS_POSIX_ACL
	sb->s_flags		|= SB_POSIXACL;
#endif
	sb->s_op		= &sagefs_super_ops;
	sb->s_xattr		= sagefs_xattr_handlers;
	sb->s_d_flags		= DCACHE_DONTCACHE;
	sb->s_time_gran		= 1;

	root = sagefs_get_inode(sb, NULL, S_IFDIR | sbi->root_mode, 0, &err);
	if (!root)
		return err;

	root->i_uid = sbi->root_uid;
	root->i_gid = sbi->root_gid;
	set_nlink(root, 2);
	sb->s_root = d_make_root(root);
	if (!sb->s_root)
		return -ENOMEM;

	return 0;
}

enum {
	Opt_size,
	Opt_nr_blocks,
	Opt_nr_inodes,
	Opt_mode,
	Opt_uid,
	Opt_gid,
	Opt_noswap,
};

static const struct fs_parameter_spec sagefs_fs_parameters[] = {
	fsparam_string("size", Opt_size),
	fsparam_string("nr_blocks", Opt_nr_blocks),
	fsparam_string("nr_inodes", Opt_nr_inodes),
	fsparam_u32oct("mode", Opt_mode),
	fsparam_uid("uid", Opt_uid),
	fsparam_gid("gid", Opt_gid),
	fsparam_flag("noswap", Opt_noswap),
	{}
};

static int sagefs_parse_param(struct fs_context *fc, struct fs_parameter *param)
{
	struct sagefs_sb_info *sbi = fc->s_fs_info;
	struct fs_parse_result result;
	unsigned long long value;
	char *end;
	int opt;

	opt = fs_parse(fc, sagefs_fs_parameters, param, &result);
	if (opt < 0)
		return opt;

	switch (opt) {
	case Opt_size:
		value = memparse(param->string, &end);
		if (*end == '%') {
			u64 pages = totalram_pages();
			u64 bytes;

			if (check_mul_overflow(value, pages, &bytes) ||
			    check_mul_overflow(bytes, (u64)PAGE_SIZE, &bytes))
				return -EINVAL;
			do_div(bytes, 100);
			value = bytes;
			end++;
		}
		if (*end)
			return -EINVAL;
		sbi->max_blocks = (unsigned long)min_t(u64,
						      value / PAGE_SIZE +
						      (value % PAGE_SIZE != 0),
						      (u64)(MAX_LFS_FILESIZE >> PAGE_SHIFT));
		sbi->seen |= SAGEFS_SEEN_BLOCKS;
		return 0;
	case Opt_nr_blocks:
		value = memparse(param->string, &end);
		if (*end)
			return -EINVAL;
		sbi->max_blocks = (unsigned long)min_t(u64, value,
						      (u64)(MAX_LFS_FILESIZE >> PAGE_SHIFT));
		sbi->seen |= SAGEFS_SEEN_BLOCKS;
		return 0;
	case Opt_nr_inodes:
		value = memparse(param->string, &end);
		if (*end)
			return -EINVAL;
		sbi->max_inodes = (unsigned long)min_t(u64, value, ULONG_MAX);
		sbi->seen |= SAGEFS_SEEN_INODES;
		return 0;
	case Opt_mode:
		sbi->root_mode = result.uint_32 & 07777;
		sbi->seen |= SAGEFS_SEEN_MODE;
		return 0;
	case Opt_uid:
		if (!kuid_has_mapping(fc->user_ns, result.uid))
			return -EINVAL;
		sbi->root_uid = result.uid;
		sbi->seen |= SAGEFS_SEEN_UID;
		return 0;
	case Opt_gid:
		if (!kgid_has_mapping(fc->user_ns, result.gid))
			return -EINVAL;
		sbi->root_gid = result.gid;
		sbi->seen |= SAGEFS_SEEN_GID;
		return 0;
	case Opt_noswap:
		sbi->noswap = true;
		sbi->seen |= SAGEFS_SEEN_NOSWAP;
		return 0;
	default:
		return -EINVAL;
	}
}

static int sagefs_reconfigure(struct fs_context *fc)
{
	struct sagefs_sb_info *new = fc->s_fs_info;
	struct sagefs_sb_info *sbi = fc->root->d_sb->s_fs_info;
	struct shmem_sb_info *backing_sbi = NULL;
	unsigned long used_blocks = 0;
	unsigned long used_inodes;

	if (sbi->backing_mnt)
		backing_sbi = sbi->backing_mnt->mnt_sb->s_fs_info;

	if (new->seen & (SAGEFS_SEEN_MODE | SAGEFS_SEEN_UID | SAGEFS_SEEN_GID))
		return invalfc(fc, "cannot change root mode or ownership on remount");

	down_write(&sbi->account_lock);
	if ((new->seen & SAGEFS_SEEN_BLOCKS) && new->max_blocks) {
		used_blocks = (unsigned long)atomic_long_read(&sbi->used_blocks);
		if (backing_sbi) {
			unsigned long backing_used =
				(unsigned long)percpu_counter_sum_positive(
					&backing_sbi->used_blocks);

			if (backing_used > sbi->reserve_blocks)
				used_blocks += backing_used -
					sbi->reserve_blocks;
		}
		if (used_blocks > new->max_blocks) {
			up_write(&sbi->account_lock);
			return invalfc(fc, "size is smaller than current usage");
		}
	}

	used_inodes = (unsigned long)atomic_long_read(&sbi->used_inodes);
	if ((new->seen & SAGEFS_SEEN_INODES) && new->max_inodes &&
	    used_inodes > new->max_inodes) {
		up_write(&sbi->account_lock);
		return invalfc(fc, "inode limit is smaller than current usage");
	}

	if ((new->seen & SAGEFS_SEEN_NOSWAP) && new->noswap && !sbi->noswap) {
		up_write(&sbi->account_lock);
		return invalfc(fc, "cannot enable noswap on remount");
	}

	if (new->seen & SAGEFS_SEEN_BLOCKS) {
		sbi->max_blocks = new->max_blocks;
		sagefs_update_backing_limit(sbi);
	}

	if (new->seen & SAGEFS_SEEN_INODES)
		sbi->max_inodes = new->max_inodes;

	up_write(&sbi->account_lock);
	return 0;
}

static void sagefs_free_fc(struct fs_context *fc)
{
	kfree(fc->s_fs_info);
	fc->s_fs_info = NULL;
}

static const struct fs_context_operations sagefs_context_ops = {
	.free		= sagefs_free_fc,
	.parse_param	= sagefs_parse_param,
	.get_tree	= sagefs_get_tree,
	.reconfigure	= sagefs_reconfigure,
};

static int sagefs_get_tree(struct fs_context *fc)
{
	return get_tree_nodev(fc, sagefs_fill_super);
}

static int sagefs_init_fs_context(struct fs_context *fc)
{
	struct sagefs_sb_info *sbi;

	sbi = kzalloc(sizeof(*sbi), GFP_KERNEL);
	if (!sbi)
		return -ENOMEM;

	sbi->max_blocks = totalram_pages() / 2;
	if (!sbi->max_blocks)
		sbi->max_blocks = 1;
	sbi->max_inodes = totalram_pages() / 2;
	if (!sbi->max_inodes)
		sbi->max_inodes = 1;
	sbi->root_mode = 0777 | S_ISVTX;
	sbi->root_uid = current_fsuid();
	sbi->root_gid = current_fsgid();
	atomic_long_set(&sbi->used_blocks, 0);
	atomic_long_set(&sbi->used_inodes, 0);
	init_rwsem(&sbi->account_lock);

	fc->s_fs_info = sbi;
	fc->ops = &sagefs_context_ops;
	return 0;
}

static void sagefs_kill_sb(struct super_block *sb)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;

	kill_anon_super(sb);
	if (sbi) {
		if (sbi->reserve) {
			fput(sbi->reserve);
			sbi->reserve = NULL;
		}
		if (sbi->backing_mnt) {
			kern_unmount(sbi->backing_mnt);
			sbi->backing_mnt = NULL;
		}
	}
	kfree(sbi);
	sb->s_fs_info = NULL;
}

static struct file_system_type sagefs_fs_type = {
	.owner		= THIS_MODULE,
	.name		= "sagefs",
	.init_fs_context	= sagefs_init_fs_context,
	.parameters	= sagefs_fs_parameters,
	.kill_sb	= sagefs_kill_sb,
};

static int __init sagefs_init(void)
{
	int ret;

	sagefs_inode_cachep = kmem_cache_create("sagefs_inode_cache",
						sizeof(struct sagefs_inode_info),
						0, SLAB_RECLAIM_ACCOUNT | SLAB_ACCOUNT,
						sagefs_inode_init_once);
	if (!sagefs_inode_cachep)
		return -ENOMEM;

	ret = register_filesystem(&sagefs_fs_type);
	if (ret) {
		kmem_cache_destroy(sagefs_inode_cachep);
		return ret;
	}

	return 0;
}

static void __exit sagefs_exit(void)
{
	int ret;

	ret = unregister_filesystem(&sagefs_fs_type);
	if (ret)
		pr_err("sagefs: failed to unregister filesystem: %d\n", ret);
	rcu_barrier();
	if (sagefs_inode_cachep)
		kmem_cache_destroy(sagefs_inode_cachep);
}

module_init(sagefs_init);
module_exit(sagefs_exit);

MODULE_ALIAS_FS("sagefs");
MODULE_SOFTDEP("pre: tmpfs");
MODULE_LICENSE("GPL");
MODULE_AUTHOR("SageFS Contributors");
MODULE_DESCRIPTION("SageFS Linux kernel filesystem driver");
MODULE_VERSION("0.6.1");
