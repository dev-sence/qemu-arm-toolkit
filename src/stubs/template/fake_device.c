/*
 * fake_device.c — Template kernel module for fake char devices
 *
 * Creates a character device that the target ARM binary can open/ioctl/mmap.
 * Useful when the binary expects a hardware-specific kernel driver that
 * doesn't exist in the QEMU environment.
 *
 * Compile: requires aarch64 kernel headers matching the boot kernel.
 * Use Build-KernelModule.ps1 from qemu-arm-toolkit.
 */

#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/fs.h>
#include <linux/cdev.h>
#include <linux/device.h>
#include <linux/mm.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/compat.h>
#include <linux/vmalloc.h>

/* TODO: Set your device parameters */
#define DEVICE_MAJOR 30
#define DEVICE_MINOR 0
#define DEVICE_NAME  "mydevice"
#define MMAP_POOL_SIZE (16 * 1024 * 1024)  /* 16 MB */
#define MMAP_FILL_BYTE 0x00                /* fill byte for mmap pool */

static struct cdev dev_cdev;
static struct class *dev_class;
static dev_t dev_devt;
static void *mmap_pool;

static int dev_open(struct inode *inode, struct file *filp)
{
    pr_info("[%s] open() pid=%d\n", DEVICE_NAME, current->pid);
    return 0;
}

static int dev_release(struct inode *inode, struct file *filp)
{
    pr_info("[%s] close() pid=%d\n", DEVICE_NAME, current->pid);
    return 0;
}

static long dev_ioctl_common(struct file *filp, unsigned int cmd,
                             unsigned long arg, int is_compat)
{
    static int log_count = 0;

    if (log_count < 200) {
        pr_info("[%s] %sioctl cmd=0x%08x arg=0x%lx pid=%d\n",
                DEVICE_NAME, is_compat ? "compat_" : "",
                cmd, arg, current->pid);
        log_count++;
    }

    /*
     * TODO: Handle device-specific ioctls here.
     *
     * Example: echo back the first word of the arg buffer with
     * the second word zeroed (common success pattern):
     *
     * if (arg) {
     *     unsigned int buf[2];
     *     if (copy_from_user(buf, (void __user *)arg, sizeof(buf)))
     *         return 0;
     *     buf[1] = 0;  // success
     *     copy_to_user((void __user *)arg, buf, sizeof(buf));
     * }
     */

    return 0;
}

static long dev_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
    return dev_ioctl_common(filp, cmd, arg, 0);
}

#ifdef CONFIG_COMPAT
static long dev_compat_ioctl(struct file *filp, unsigned int cmd,
                             unsigned long arg)
{
    return dev_ioctl_common(filp, cmd, arg, 1);
}
#endif

static int dev_mmap(struct file *filp, struct vm_area_struct *vma)
{
    unsigned long size = vma->vm_end - vma->vm_start;
    unsigned long offset = vma->vm_pgoff << PAGE_SHIFT;
    unsigned long addr, pfn;
    char *vptr;
    unsigned long remaining;
    int ret;

    pr_info("[%s] mmap: size=%lu offset=%lu pid=%d\n",
            DEVICE_NAME, size, offset, current->pid);

    if (!mmap_pool)
        return -ENOMEM;
    if (offset >= MMAP_POOL_SIZE)
        offset = 0;
    if (offset + size > MMAP_POOL_SIZE)
        size = MMAP_POOL_SIZE - offset;

    /* Map page-by-page (required for vmalloc memory, especially with
     * ARM32 compat mmap on aarch64 kernels) */
    addr = vma->vm_start;
    vptr = (char *)mmap_pool + offset;
    remaining = size;

    while (remaining > 0) {
        pfn = vmalloc_to_pfn(vptr);
        ret = remap_pfn_range(vma, addr, pfn, PAGE_SIZE, vma->vm_page_prot);
        if (ret) {
            pr_err("[%s] remap_pfn_range failed at offset %lu\n",
                   DEVICE_NAME,
                   (unsigned long)(vptr - (char *)mmap_pool));
            return -EAGAIN;
        }
        addr += PAGE_SIZE;
        vptr += PAGE_SIZE;
        remaining -= PAGE_SIZE;
    }

    return 0;
}

static ssize_t dev_read(struct file *filp, char __user *buf,
                        size_t count, loff_t *ppos)
{
    if (clear_user(buf, count))
        return -EFAULT;
    *ppos += count;
    return count;
}

static ssize_t dev_write(struct file *filp, const char __user *buf,
                         size_t count, loff_t *ppos)
{
    *ppos += count;
    return count;
}

static const struct file_operations dev_fops = {
    .owner          = THIS_MODULE,
    .open           = dev_open,
    .release        = dev_release,
    .unlocked_ioctl = dev_ioctl,
#ifdef CONFIG_COMPAT
    .compat_ioctl   = dev_compat_ioctl,
#endif
    .mmap           = dev_mmap,
    .read           = dev_read,
    .write          = dev_write,
};

static int __init fake_device_init(void)
{
    int ret;

    pr_info("[%s] Loading fake device driver\n", DEVICE_NAME);

    mmap_pool = vmalloc(MMAP_POOL_SIZE);
    if (!mmap_pool)
        return -ENOMEM;
    memset(mmap_pool, MMAP_FILL_BYTE, MMAP_POOL_SIZE);
    pr_info("[%s] mmap pool: %d MB at %p (fill=0x%02x)\n",
            DEVICE_NAME, MMAP_POOL_SIZE / (1024*1024),
            mmap_pool, MMAP_FILL_BYTE);

    dev_devt = MKDEV(DEVICE_MAJOR, DEVICE_MINOR);
    ret = register_chrdev_region(dev_devt, 1, DEVICE_NAME);
    if (ret < 0) {
        vfree(mmap_pool);
        return ret;
    }

    cdev_init(&dev_cdev, &dev_fops);
    dev_cdev.owner = THIS_MODULE;
    ret = cdev_add(&dev_cdev, dev_devt, 1);
    if (ret < 0) {
        unregister_chrdev_region(dev_devt, 1);
        vfree(mmap_pool);
        return ret;
    }

    dev_class = class_create(DEVICE_NAME);
    if (IS_ERR(dev_class)) {
        cdev_del(&dev_cdev);
        unregister_chrdev_region(dev_devt, 1);
        vfree(mmap_pool);
        return PTR_ERR(dev_class);
    }

    device_create(dev_class, NULL, dev_devt, NULL, DEVICE_NAME);
    pr_info("[%s] Device registered: /dev/%s (major=%d, minor=%d)\n",
            DEVICE_NAME, DEVICE_NAME, DEVICE_MAJOR, DEVICE_MINOR);

    return 0;
}

static void __exit fake_device_exit(void)
{
    device_destroy(dev_class, dev_devt);
    class_destroy(dev_class);
    cdev_del(&dev_cdev);
    unregister_chrdev_region(dev_devt, 1);
    if (mmap_pool)
        vfree(mmap_pool);
    pr_info("[%s] Device unregistered\n", DEVICE_NAME);
}

module_init(fake_device_init);
module_exit(fake_device_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Fake char device for ARM binary emulation");
