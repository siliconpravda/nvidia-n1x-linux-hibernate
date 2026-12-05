// SPDX-License-Identifier: GPL-2.0
/*
 * offdiag: where does the time go between "hibernation image flushed" and the
 * real power-off?  (user 2026-12-05: laptop stays busy ~25 s after the image
 * is on disk.)  Diagnostic only.
 *
 * reboot notifier (start of kernel_power_off, before device_shutdown) starts a
 * 250 ms sampler that takes the stack of the task doing the power-off and
 * records every CHANGE of it; the POWER_OFF_PREPARE handler (after
 * device_shutdown) records the end.  The text is kept in the EFI variable
 * SurfaceOffDiag (rewritten at most once a second), because nothing reaches the
 * disk that late.  At load time the variable of the previous power-off is
 * printed to the kernel log:  rmmod offdiag; insmod offdiag.ko; dmesg | grep offdiag
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/reboot.h>
#include <linux/efi.h>
#include <linux/workqueue.h>
#include <linux/stacktrace.h>
#include <linux/kallsyms.h>
#include <linux/sched.h>
#include <linux/sched/task.h>
#include <linux/ktime.h>
#include <linux/slab.h>
#include <linux/delay.h>

static bool selftest;
module_param(selftest, bool, 0);

#define BUFSZ 3800
#define NFR 14
static efi_guid_t guid = EFI_GUID(0x5f0ffd1a, 0x6c1e, 0x4b7e, 0x9a, 0x11, 0x53, 0x75, 0x72, 0x66, 0x4f, 0x66);
static efi_char16_t vname[] = L"SurfaceOffDiag";

static char *buf;
static int len;
static DEFINE_MUTEX(lock);
static struct task_struct *tsk;
static ktime_t t0;
static unsigned long last[NFR];
static int nlast = -1, same;
static unsigned long lastwr;
static bool dirty, stopping;
static struct delayed_work dw;
static struct sys_off_handler *soh;

static long ms(void) { return (long)ktime_ms_delta(ktime_get(), t0); }

static void add(const char *fmt, ...)
{
	va_list a;

	if (len >= BUFSZ - 1)
		return;
	va_start(a, fmt);
	len += vscnprintf(buf + len, BUFSZ - len, fmt, a);
	va_end(a);
	dirty = true;
}

static void store(bool force)
{
	if (!dirty || (!force && time_before(jiffies, lastwr + HZ)))
		return;
	if (efi_rt_services_supported(EFI_RT_SUPPORTED_SET_VARIABLE))
		efivar_set_variable(vname, &guid, EFI_VARIABLE_NON_VOLATILE |
				    EFI_VARIABLE_BOOTSERVICE_ACCESS | EFI_VARIABLE_RUNTIME_ACCESS,
				    len, buf);
	lastwr = jiffies;
	dirty = false;
}

static void sample(struct work_struct *w)
{
	unsigned long e[NFR];
	char sym[KSYM_SYMBOL_LEN];
	int n, i;

	mutex_lock(&lock);
	if (stopping || !tsk)
		goto out;
	n = stack_trace_save_tsk(tsk, e, NFR, 0);
	if (n == nlast && !memcmp(e, last, n * sizeof(e[0]))) {
		same++;
	} else {
		if (same)
			add(" x%d\n", same + 1);
		else if (nlast >= 0)
			add("\n");
		same = 0;
		nlast = n;
		memcpy(last, e, n * sizeof(e[0]));
		add("%ld %c%d:", ms(), task_is_running(tsk) ? 'R' : 'S', task_cpu(tsk));
		for (i = 0; i < n; i++) {
			char *p;

			sprint_symbol_no_offset(sym, e[i]);
			p = strchr(sym, ' ');	/* drop " [module]" */
			if (p)
				*p = 0;
			if (!strcmp(sym, "__switch_to") || !strcmp(sym, "__schedule") ||
			    !strcmp(sym, "schedule") || !strcmp(sym, "el0_svc") ||
			    !strncmp(sym, "el0", 3) || !strncmp(sym, "invoke_syscall", 14) ||
			    !strncmp(sym, "do_el0", 6) || !strncmp(sym, "__arm64_sys", 11))
				continue;
			add(" %s", sym);
		}
	}
	store(false);
	schedule_delayed_work(&dw, msecs_to_jiffies(250));
out:
	mutex_unlock(&lock);
}

static int rb(struct notifier_block *nb, unsigned long action, void *d)
{
	mutex_lock(&lock);
	t0 = ktime_get();
	tsk = current;
	len = 0;
	nlast = -1;
	same = 0;
	stopping = false;
	add("offdiag action=%lu up=%lld s task=%s\n", action,
	    (long long)ktime_to_ms(t0) / 1000, current->comm);
	store(true);
	mutex_unlock(&lock);
	schedule_delayed_work(&dw, msecs_to_jiffies(100));
	return NOTIFY_DONE;
}
static struct notifier_block nb = { .notifier_call = rb, .priority = INT_MAX };

static int prep(struct sys_off_data *d)
{
	mutex_lock(&lock);
	stopping = true;
	if (same)
		add(" x%d", same + 1);
	add("\nEND device_shutdown done at %ld ms\n", ms());
	store(true);
	mutex_unlock(&lock);
	return NOTIFY_DONE;
}

static int __init od_init(void)
{
	unsigned long sz = BUFSZ;
	char *s, *l;
	int r;

	buf = kzalloc(BUFSZ + 1, GFP_KERNEL);
	if (!buf)
		return -ENOMEM;
	if (!efivar_get_variable(vname, &guid, NULL, &sz, buf) && sz) {
		buf[min_t(unsigned long, sz, BUFSZ)] = 0;
		pr_info("offdiag: record of the previous power-off (%lu bytes):\n", sz);
		for (s = buf; (l = strsep(&s, "\n")) != NULL; )
			if (*l)
				pr_info("offdiag: | %s\n", l);
	} else {
		pr_info("offdiag: no previous record\n");
	}
	INIT_DELAYED_WORK(&dw, sample);
	r = register_reboot_notifier(&nb);
	if (r) {
		kfree(buf);
		return r;
	}
	soh = register_sys_off_handler(SYS_OFF_MODE_POWER_OFF_PREPARE, SYS_OFF_PRIO_LOW, prep, NULL);
	if (IS_ERR(soh))
		soh = NULL;
	if (selftest) {	/* exercise sampler + EFI write without a power-off */
		rb(NULL, 99, NULL);
		msleep(1200);
		prep(NULL);
	}
	return 0;
}

static void __exit od_exit(void)
{
	unregister_reboot_notifier(&nb);
	if (soh)
		unregister_sys_off_handler(soh);
	mutex_lock(&lock);
	stopping = true;
	mutex_unlock(&lock);
	cancel_delayed_work_sync(&dw);
	kfree(buf);
}
module_init(od_init);
module_exit(od_exit);
MODULE_LICENSE("GPL");
MODULE_IMPORT_NS("EFIVAR");
MODULE_DESCRIPTION("time the hibernate power-off phase (diagnostic)");
