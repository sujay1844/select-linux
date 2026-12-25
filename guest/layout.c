// Prints where the kernel keeps things, for the SQL views that read its memory.
#include <linux/kbuild.h>
#include <linux/sched.h>
#include <linux/sched/signal.h>
#include <linux/mm_types.h>
#include <linux/fs.h>
#include <linux/dcache.h>
#include <linux/xarray.h>
#include <linux/nsproxy.h>
#include <linux/cred.h>
#include "../fs/mount.h"
int main(void) {
#define AT(name, type, member) DEFINE(name, offsetof(struct type, member))
    AT(task_state, task_struct, __state); AT(task_tasks, task_struct, tasks); AT(task_pid, task_struct, pid); AT(task_tgid, task_struct, tgid);
    AT(task_comm, task_struct, comm); AT(task_parent, task_struct, real_parent); AT(task_mm, task_struct, mm); AT(task_utime, task_struct, utime);
    AT(task_stime, task_struct, stime); AT(task_start_time, task_struct, start_time); AT(task_nsproxy, task_struct, nsproxy); AT(task_cred, task_struct, cred);
    AT(cred_uid, cred, uid); AT(mm_total_vm, mm_struct, total_vm); AT(mm_arg_start, mm_struct, arg_start); AT(mm_arg_end, mm_struct, arg_end); AT(mm_pgd, mm_struct, pgd);
    AT(nsproxy_mnt_ns, nsproxy, mnt_ns); AT(mnt_ns_root, mnt_namespace, root);
    AT(mount_root, mount, mnt.mnt_root); AT(mount_mountpoint, mount, mnt_mountpoint); AT(mount_mounts, mount, mnt_mounts); AT(mount_child, mount, mnt_child);
    AT(mount_sb, mount, mnt.mnt_sb); AT(sb_type, super_block, s_type); AT(fstype_name, file_system_type, name);
    AT(dentry_name, dentry, d_name.name); AT(dentry_len, dentry, d_name.len); AT(dentry_inode, dentry, d_inode); AT(dentry_children, dentry, d_children); AT(dentry_sib, dentry, d_sib);
    AT(inode_mode, inode, i_mode); AT(inode_uid, inode, i_uid); AT(inode_ino, inode, i_ino); AT(inode_size, inode, i_size); AT(inode_mtime, inode, i_mtime_sec); AT(inode_link, inode, i_link);
    AT(inode_pages, inode, i_data.i_pages.xa_head); AT(xa_node_shift, xa_node, shift); AT(xa_node_slots, xa_node, slots);
    DEFINE(xa_chunk_shift, XA_CHUNK_SHIFT); DEFINE(page_size, sizeof(struct page));
    return 0;
}
