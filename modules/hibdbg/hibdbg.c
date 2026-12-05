// SPDX-License-Identifier: GPL-2.0
/*
 * hibdbg - persistent kernel log for hibernate debugging (Surface Laptop Ultra).
 *
 * Copies every printk record (independent of console loglevel) to the raw
 * sectors of a preallocated file (/hibdbg.img), bypassing the filesystem the
 * same way the swap file is used, so it is safe across hibernate/restore and
 * survives a cold power-off. Each kernel instance (normal boot, resume loader)
 * gets its own slot; a restored kernel continues the slot of the kernel that
 * hibernated. Writes use FUA (NVMe has a volatile write cache).
 *
 * The file is created by hibdbg-setup.sh, which writes a header with magic and
 * slot index into every slot; the module refuses to write if they don't match.
 */
#include <linux/module.h>
#include <linux/kthread.h>
#include <linux/blkdev.h>
#include <linux/bio.h>
#include <linux/kmsg_dump.h>
#include <linux/platform_device.h>
#include <linux/utsname.h>
#include <linux/delay.h>
#include <linux/wait.h>
#include <linux/pm.h>
#include <linux/reboot.h>

#define HD_MAGIC "HIBDBG01"
#define HD_BLK 4096
#define HD_MAXEXT 64

static char *dev = "259:6";
module_param(dev, charp, 0444);
static char *extents = "";		/* "pblk:len,..." in 4K blocks, partition-relative */
module_param(extents, charp, 0444);
static unsigned int slots = 8;
module_param(slots, uint, 0444);
static unsigned int poll_ms = 200;
module_param(poll_ms, uint, 0644);
static char *tag = "";
module_param(tag, charp, 0444);

struct hd_header {
	char magic[8];
	__le32 version, slot;
	__le64 epoch, head, data_cap;
	__le32 restores, flushes;
	__le64 real_sec, boot_ns;
	char release[65];
	char state[63];
	char note[192];
};

static u64 ext_pblk[HD_MAXEXT], ext_len[HD_MAXEXT];
static int n_ext;
static u64 total_blocks, slot_blocks;

static struct file *bfile;
static struct block_device *bdev;
static DEFINE_MUTEX(hd_lock);
static struct task_struct *hd_thread;
static DECLARE_WAIT_QUEUE_HEAD(hd_wq);
static bool hd_kick, hd_disabled, hd_paused;
static atomic_t hd_waking = ATOMIC_INIT(0), hd_restored = ATOMIC_INIT(0);

static struct kmsg_dump_iter iter;
static char *line;
static u8 *stage, *hdrbuf;
static u64 stage_blk = U64_MAX;
static u32 my_slot;
static u64 my_epoch, head, data_cap;
static u32 restores, flushes;
static char state[63] = "loaded";
static struct platform_device *pdev;

static u64 lblk_to_pblk(u64 l)
{
	int i;

	for (i = 0; i < n_ext; i++) {
		if (l < ext_len[i])
			return ext_pblk[i] + l;
		l -= ext_len[i];
	}
	return U64_MAX;
}

static int rw_lblk(u64 l, void *buf, blk_opf_t op)
{
	u64 p = lblk_to_pblk(l);
	struct bio *bio;
	int ret;

	if (p == U64_MAX || !bdev)
		return -EINVAL;
	bio = bio_alloc(bdev, 1, op | REQ_SYNC, GFP_NOIO);
	bio->bi_iter.bi_sector = p * (HD_BLK >> 9);
	__bio_add_page(bio, virt_to_page(buf), HD_BLK, offset_in_page(buf));
	ret = submit_bio_wait(bio);
	bio_put(bio);
	return ret;
}

static u64 slot_first(u32 s) { return (u64)s * slot_blocks; }

static int write_header(bool flush)
{
	struct hd_header *h = (void *)hdrbuf;

	memset(hdrbuf, 0, HD_BLK);
	memcpy(h->magic, HD_MAGIC, 8);
	h->version = cpu_to_le32(1);
	h->slot = cpu_to_le32(my_slot);
	h->epoch = cpu_to_le64(my_epoch);
	h->head = cpu_to_le64(head);
	h->data_cap = cpu_to_le64(data_cap);
	h->restores = cpu_to_le32(restores);
	h->flushes = cpu_to_le32(flushes);
	h->real_sec = cpu_to_le64(ktime_get_real_seconds());
	h->boot_ns = cpu_to_le64(ktime_get_boottime_ns());
	strscpy(h->release, init_utsname()->release, sizeof(h->release));
	strscpy(h->state, state, sizeof(h->state));
	strscpy(h->note, tag, sizeof(h->note));
	return rw_lblk(slot_first(my_slot), hdrbuf,
		       REQ_OP_WRITE | REQ_FUA | (flush ? REQ_PREFLUSH : 0));
}

/* data block index (0-based within slot data area) -> logical block */
static u64 data_lblk(u64 d) { return slot_first(my_slot) + 1 + d; }

static int stage_out(void)
{
	if (stage_blk == U64_MAX)
		return 0;
	return rw_lblk(data_lblk(stage_blk), stage, REQ_OP_WRITE | REQ_FUA);
}

static int append(const char *s, size_t n)
{
	int ret;

	while (n) {
		u64 pos = head % data_cap;
		u64 b = pos / HD_BLK;
		size_t off = pos % HD_BLK, c = min_t(size_t, n, HD_BLK - off);

		if (b != stage_blk) {
			ret = stage_out();
			if (ret)
				return ret;
			stage_blk = b;
			if (off)	/* resync after restore: keep what is on disk */
				rw_lblk(data_lblk(b), stage, REQ_OP_READ);
			else
				memset(stage, 0, HD_BLK);
		}
		memcpy(stage + off, s, c);
		head += c; s += c; n -= c;
	}
	return 0;
}

/* read all slot headers; verify; pick slot = (max epoch + 1) % slots */
static int open_and_pick(void)
{
	unsigned int maj, min;
	struct file *f;
	u64 maxe = 0;
	u32 s;

	if (sscanf(dev, "%u:%u", &maj, &min) != 2)
		return -EINVAL;
	f = bdev_file_open_by_dev(MKDEV(maj, min), BLK_OPEN_READ | BLK_OPEN_WRITE, NULL, NULL);
	if (IS_ERR(f))
		return PTR_ERR(f);
	bfile = f;
	bdev = file_bdev(f);
	for (s = 0; s < slots; s++) {
		struct hd_header *h = (void *)hdrbuf;

		if (rw_lblk(slot_first(s), hdrbuf, REQ_OP_READ) ||
		    memcmp(h->magic, HD_MAGIC, 8) || le32_to_cpu(h->slot) != s) {
			pr_err("hibdbg: slot %u header mismatch - refusing to write (re-run hibdbg-setup.sh)\n", s);
			hd_disabled = true;
			return -EIO;
		}
		maxe = max_t(u64, maxe, le64_to_cpu(h->epoch));
	}
	my_epoch = maxe + 1;
	my_slot = my_epoch % slots;
	head = 0;
	stage_blk = U64_MAX;
	pr_info("hibdbg: logging to %s slot %u epoch %llu (%llu KiB ring)\n",
		dev, my_slot, my_epoch, data_cap >> 10);
	return write_header(true);
}

/* after a hibernation restore the disk head may be ahead of the image's */
static void resync_after_restore(void)
{
	struct hd_header *h = (void *)hdrbuf;

	if (!rw_lblk(slot_first(my_slot), hdrbuf, REQ_OP_READ) &&
	    !memcmp(h->magic, HD_MAGIC, 8) && le64_to_cpu(h->epoch) == my_epoch &&
	    le64_to_cpu(h->head) > head)
		head = le64_to_cpu(h->head);
	stage_blk = U64_MAX;
	restores++;
}

static bool ancestors_awake(void)
{
	struct device *d;

	if (!bdev)
		return true;
	for (d = disk_to_dev(bdev->bd_disk); d; d = d->parent)
		if (d->power.is_suspended)
			return false;
	return true;
}

static void drain(const char *why, bool force)
{
	static const char rmark[] = "<5>[hibdbg] ===== restored kernel continues here =====\n";
	size_t len;
	bool any = false;

	mutex_lock(&hd_lock);
	if (hd_disabled)
		goto out;
	if (hd_paused && !force) {
		if (!atomic_read(&hd_waking) || !ancestors_awake())
			goto out;
		hd_paused = false;
	}
	if (!bdev && open_and_pick())
		goto out;
	if (atomic_xchg(&hd_restored, 0)) {
		resync_after_restore();
		append(rmark, sizeof(rmark) - 1);
		any = true;
	}
	while (kmsg_dump_get_line(&iter, true, line, 2048, &len)) {
		if (append(line, len))
			goto out;
		any = true;
	}
	if (any || force) {
		strscpy(state, why, sizeof(state));
		flushes++;
		if (!stage_out())
			write_header(false);
	}
out:
	mutex_unlock(&hd_lock);
}

static int hd_fn(void *unused)
{
	while (!kthread_should_stop()) {
		wait_event_timeout(hd_wq, hd_kick || kthread_should_stop(),
				   msecs_to_jiffies(poll_ms));
		hd_kick = false;
		drain("run", false);
	}
	return 0;
}

static void kick(void) { hd_kick = true; wake_up(&hd_wq); }

static int hd_prepare(struct device *d)
{
	drain("pm-prepare", true);	/* devices are all still up here */
	mutex_lock(&hd_lock);
	hd_paused = true;		/* no I/O until the disk is awake again */
	atomic_set(&hd_waking, 0);
	mutex_unlock(&hd_lock);
	return 0;
}
static int hd_thaw_early(struct device *d) { atomic_set(&hd_waking, 1); return 0; }
static int hd_restore_early(struct device *d)
{
	atomic_set(&hd_restored, 1);
	atomic_set(&hd_waking, 1);
	return 0;
}
static int hd_resume_early(struct device *d) { atomic_set(&hd_waking, 1); return 0; }
static void hd_complete(struct device *d) { atomic_set(&hd_waking, 1); kick(); }

static const struct dev_pm_ops hd_pm = {
	.prepare = hd_prepare,
	.complete = hd_complete,
	.thaw_early = hd_thaw_early,
	.restore_early = hd_restore_early,
	.resume_early = hd_resume_early,
};

static void hd_shutdown(struct platform_device *p)
{
	/* hibernate power-off and normal shutdown: disk still up (we are shut down first) */
	mutex_lock(&hd_lock);
	hd_paused = false;
	mutex_unlock(&hd_lock);
	drain("shutdown", true);
}

static struct platform_driver hd_driver = {
	.driver = { .name = "hibdbg", .pm = &hd_pm },
	.shutdown = hd_shutdown,
};

static int parse_extents(void)
{
	char *s = extents;

	while (*s && n_ext < HD_MAXEXT) {
		unsigned long long p, l;
		int n;

		if (sscanf(s, "%llu:%llu%n", &p, &l, &n) != 2)
			return -EINVAL;
		ext_pblk[n_ext] = p; ext_len[n_ext] = l; n_ext++;
		total_blocks += l;
		s += n;
		if (*s == ',')
			s++;
	}
	return n_ext ? 0 : -EINVAL;
}

static int __init hd_init(void)
{
	int ret = parse_extents();

	if (ret) {
		pr_err("hibdbg: bad/missing extents= parameter\n");
		return ret;
	}
	if (!slots || total_blocks / slots < 16)
		return -EINVAL;
	slot_blocks = total_blocks / slots;
	data_cap = (slot_blocks - 1) * HD_BLK;
	line = kmalloc(2048, GFP_KERNEL);
	stage = (void *)__get_free_page(GFP_KERNEL);
	hdrbuf = (void *)__get_free_page(GFP_KERNEL);
	if (!line || !stage || !hdrbuf)
		return -ENOMEM;
	kmsg_dump_rewind(&iter);	/* whole kernel log from the beginning of this boot */
	ret = platform_driver_register(&hd_driver);
	if (ret)
		return ret;
	pdev = platform_device_register_simple("hibdbg", -1, NULL, 0);
	if (IS_ERR(pdev)) {
		platform_driver_unregister(&hd_driver);
		return PTR_ERR(pdev);
	}
	hd_thread = kthread_run(hd_fn, NULL, "hibdbg");
	return 0;
}

static void __exit hd_exit(void)
{
	kthread_stop(hd_thread);
	drain("unload", true);
	platform_device_unregister(pdev);
	platform_driver_unregister(&hd_driver);
	if (bfile)
		fput(bfile);
	kfree(line);
	free_page((unsigned long)stage);
	free_page((unsigned long)hdrbuf);
}

module_init(hd_init);
module_exit(hd_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Persistent raw-disk kernel log for hibernate debugging");
