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
#include <linux/namei.h>
#include <linux/mount.h>
#include <linux/pagemap.h>
#include <linux/errno.h>
#include <linux/string.h>
#include <linux/init.h>
#include <linux/fs_context.h>
#include <linux/mnt_idmapping.h>
#include <linux/ramfs.h>

#define SAGEFS_MAGIC 0x53414745

struct sagefs_inode_info {
	struct inode vfs_inode;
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

	kmem_cache_free(sagefs_inode_cachep, ei);
}

static void sagefs_inode_init_once(void *data)
{
	struct sagefs_inode_info *ei = data;

	inode_init_once(&ei->vfs_inode);
}

static struct inode *sagefs_get_inode(struct super_block *sb,
				      const struct inode *dir,
				      umode_t mode, dev_t dev)
{
	struct inode *inode = new_inode(sb);

	if (!inode)
		return NULL;

	inode->i_ino = get_next_ino();
	inode_init_owner(&nop_mnt_idmap, inode, dir, mode);
	inode->i_mapping->a_ops = &ram_aops;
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
	struct inode *inode = sagefs_get_inode(dir->i_sb, dir, mode, dev);

	if (!inode)
		return -ENOSPC;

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

	inode = sagefs_get_inode(dir->i_sb, dir, S_IFLNK | S_IRWXUGO, 0);
	if (!inode)
		return -ENOSPC;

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

static const struct super_operations sagefs_super_ops = {
	.alloc_inode	= sagefs_alloc_inode,
	.destroy_inode	= sagefs_destroy_inode,
	.drop_inode	= inode_just_drop,
	.statfs		= simple_statfs,
};

static int sagefs_fill_super(struct super_block *sb, struct fs_context *fc)
{
	struct inode *root;

	sb->s_maxbytes		= MAX_LFS_FILESIZE;
	sb->s_blocksize		= PAGE_SIZE;
	sb->s_blocksize_bits	= PAGE_SHIFT;
	sb->s_magic		= SAGEFS_MAGIC;
	sb->s_op		= &sagefs_super_ops;
	sb->s_d_flags		= DCACHE_DONTCACHE;
	sb->s_time_gran		= 1;

	root = sagefs_get_inode(sb, NULL, S_IFDIR | 0755, 0);
	if (!root)
		return -ENOMEM;

	set_nlink(root, 2);
	sb->s_root = d_make_root(root);
	if (!sb->s_root)
		return -ENOMEM;

	return 0;
}

static const struct fs_context_operations sagefs_context_ops = {
	.get_tree	= sagefs_get_tree,
};

static int sagefs_get_tree(struct fs_context *fc)
{
	return get_tree_nodev(fc, sagefs_fill_super);
}

static int sagefs_init_fs_context(struct fs_context *fc)
{
	fc->ops = &sagefs_context_ops;
	return 0;
}

static void sagefs_kill_sb(struct super_block *sb)
{
	kill_anon_super(sb);
}

static struct file_system_type sagefs_fs_type = {
	.owner		= THIS_MODULE,
	.name		= "sagefs",
	.init_fs_context	= sagefs_init_fs_context,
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
MODULE_VERSION("0.3.0");
