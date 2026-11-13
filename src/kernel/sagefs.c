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
#include <linux/highmem.h>
#include <linux/seq_file.h>

#define SAGEFS_MAGIC 0x53414745
#define SAGEFS_NAME_MAX 255

struct sagefs_inode_info {
	struct inode vfs_inode;
};

struct sagefs_sb_info {
	unsigned long max_blocks;
	unsigned long max_inodes;
	atomic_long_t used_blocks;
	atomic_long_t used_inodes;
};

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

	if (sb && sb->s_fs_info)
		atomic_long_dec(&((struct sagefs_sb_info *)sb->s_fs_info)->used_inodes);
	kmem_cache_free(sagefs_inode_cachep, ei);
}

static void sagefs_inode_init_once(void *data)
{
	struct sagefs_inode_info *ei = data;

	inode_init_once(&ei->vfs_inode);
}

static int sagefs_charge_blocks(struct super_block *sb, unsigned long nr)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;
	long used;

	used = atomic_long_add_return(nr, &sbi->used_blocks);
	if ((unsigned long)used > sbi->max_blocks) {
		atomic_long_sub(nr, &sbi->used_blocks);
		return -ENOSPC;
	}

	return 0;
}

static int sagefs_read_folio(struct file *file, struct folio *folio)
{
	struct inode *inode = folio->mapping->host;
	struct sagefs_sb_info *sbi = inode->i_sb->s_fs_info;

	if (!folio_test_uptodate(folio)) {
		if (!folio->private) {
			if (sagefs_charge_blocks(inode->i_sb, 1)) {
				generic_error_remove_folio(folio->mapping, folio);
				folio_unlock(folio);
				return -ENOSPC;
			}
			folio->private = sbi;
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

	if (!folio_test_uptodate(*foliop) && !(*foliop)->private) {
		if (sagefs_charge_blocks(inode->i_sb, 1)) {
			generic_error_remove_folio(mapping, *foliop);
			folio_unlock(*foliop);
			folio_put(*foliop);
			return -ENOSPC;
		}
		(*foliop)->private = sbi;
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
	struct sagefs_sb_info *sbi = folio->private;

	if (sbi) {
		atomic_long_dec(&sbi->used_blocks);
		folio->private = NULL;
	}
}

static const struct address_space_operations sagefs_aops = {
	.read_folio	= sagefs_read_folio,
	.write_begin	= sagefs_write_begin,
	.write_end	= sagefs_write_end,
	.dirty_folio	= noop_dirty_folio,
	.free_folio	= sagefs_free_folio,
};

static int sagefs_charge_inode(struct super_block *sb)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;
	long used;

	if (sbi->max_inodes) {
		used = atomic_long_add_return(1, &sbi->used_inodes);
		if ((unsigned long)used > sbi->max_inodes) {
			atomic_long_sub(1, &sbi->used_inodes);
			return -ENOSPC;
		}
	} else {
		atomic_long_inc(&sbi->used_inodes);
	}

	return 0;
}

static void sagefs_uncharge_inode(struct super_block *sb)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;

	if (sbi)
		atomic_long_dec(&sbi->used_inodes);
}

static struct inode *sagefs_get_inode(struct super_block *sb,
				      const struct inode *dir,
				      umode_t mode, dev_t dev, int *errp)
{
	struct inode *inode;
	int err;

	err = sagefs_charge_inode(sb);
	if (err) {
		*errp = err;
		return NULL;
	}

	inode = new_inode(sb);
	if (!inode) {
		sagefs_uncharge_inode(sb);
		*errp = -ENOMEM;
		return NULL;
	}

	*errp = 0;

	inode->i_ino = get_next_ino();
	inode_init_owner(&nop_mnt_idmap, inode, dir, mode);
	inode->i_mapping->a_ops = &sagefs_aops;
	mapping_set_gfp_mask(inode->i_mapping, GFP_HIGHUSER);
	mapping_set_unevictable(inode->i_mapping);
	simple_inode_init_ts(inode);

	switch (mode & S_IFMT) {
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
		init_special_inode(inode, mode, dev);
		break;
	}

	return inode;
}

static int sagefs_mknod(struct mnt_idmap *idmap, struct inode *dir,
			struct dentry *dentry, umode_t mode, dev_t dev)
{
	int err;
	struct inode *inode = sagefs_get_inode(dir->i_sb, dir, mode, dev, &err);

	if (!inode)
		return err;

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

	d_make_persistent(dentry, inode);
	inode_set_mtime_to_ts(dir, inode_set_ctime_current(dir));
	return 0;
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
	.setattr	= simple_setattr,
	.getattr	= simple_getattr,
};

static const struct inode_operations sagefs_file_inode_ops = {
	.setattr	= simple_setattr,
	.getattr	= simple_getattr,
};

static const struct file_operations sagefs_file_ops = {
	.owner		= THIS_MODULE,
	.llseek		= generic_file_llseek,
	.read_iter	= generic_file_read_iter,
	.write_iter	= generic_file_write_iter,
	.mmap		= generic_file_mmap,
	.fsync		= noop_fsync,
};

static int sagefs_statfs(struct dentry *dentry, struct kstatfs *buf)
{
	struct sagefs_sb_info *sbi = dentry->d_sb->s_fs_info;
	unsigned long used_blocks = (unsigned long)atomic_long_read(&sbi->used_blocks);
	unsigned long used_inodes = (unsigned long)atomic_long_read(&sbi->used_inodes);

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

	seq_printf(m, ",size=%llu,nr_inodes=%lu",
		   (unsigned long long)sbi->max_blocks << PAGE_SHIFT,
		   sbi->max_inodes);
	return 0;
}

static const struct super_operations sagefs_super_ops = {
	.alloc_inode	= sagefs_alloc_inode,
	.destroy_inode	= sagefs_destroy_inode,
	.drop_inode	= inode_just_drop,
	.statfs		= sagefs_statfs,
	.show_options	= sagefs_show_options,
};

static int sagefs_fill_super(struct super_block *sb, struct fs_context *fc)
{
	struct sagefs_sb_info *sbi = sb->s_fs_info;
	struct inode *root;
	int err;

	if (!sbi)
		return -ENOMEM;

	sb->s_maxbytes		= MAX_LFS_FILESIZE;
	sb->s_blocksize		= PAGE_SIZE;
	sb->s_blocksize_bits	= PAGE_SHIFT;
	sb->s_magic		= SAGEFS_MAGIC;
	sb->s_op		= &sagefs_super_ops;
	sb->s_d_flags		= DCACHE_DONTCACHE;
	sb->s_time_gran		= 1;

	root = sagefs_get_inode(sb, NULL, S_IFDIR | 0755, 0, &err);
	if (!root)
		return err;

	set_nlink(root, 2);
	sb->s_root = d_make_root(root);
	if (!sb->s_root)
		return -ENOMEM;

	return 0;
}

enum {
	Opt_size,
	Opt_nr_inodes,
};

static const struct fs_parameter_spec sagefs_fs_parameters[] = {
	fsparam_string("size", Opt_size),
	fsparam_string("nr_inodes", Opt_nr_inodes),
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

	value = memparse(param->string, &end);
	if (*end)
		return -EINVAL;

	switch (opt) {
	case Opt_size:
		if (!value)
			return -EINVAL;
		sbi->max_blocks = (unsigned long)min_t(u64,
						      value >> PAGE_SHIFT,
						      ULONG_MAX);
		if (!sbi->max_blocks)
			sbi->max_blocks = 1;
		return 0;
	case Opt_nr_inodes:
		sbi->max_inodes = (unsigned long)min_t(u64, value, ULONG_MAX);
		return 0;
	default:
		return -EINVAL;
	}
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
	atomic_long_set(&sbi->used_blocks, 0);
	atomic_long_set(&sbi->used_inodes, 0);

	fc->s_fs_info = sbi;
	fc->ops = &sagefs_context_ops;
	return 0;
}

static void sagefs_kill_sb(struct super_block *sb)
{
	kill_anon_super(sb);
	kfree(sb->s_fs_info);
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
	unregister_filesystem(&sagefs_fs_type);
	rcu_barrier();
	if (sagefs_inode_cachep)
		kmem_cache_destroy(sagefs_inode_cachep);
}

module_init(sagefs_init);
module_exit(sagefs_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("SageFS Contributors");
MODULE_DESCRIPTION("SageFS Linux kernel filesystem driver");
MODULE_VERSION("0.4.0");
