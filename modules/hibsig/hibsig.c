// SPDX-License-Identifier: GPL-2.0
/*
 * hibsig: clear swsusp_hardware_signature in the running kernel, so the next
 * hibernation image is written without SF_HW_SIG and the resume boot does not
 * compare the ACPI FACS hardware signature (it changes between boots on this
 * firmware for an unknown reason: hibsess38a, hibsess56a).
 * addr = address of swsusp_hardware_signature from /proc/kallsyms,
 * expect = value it must hold now (safety check). Init always fails with
 * -ECANCELED after the write, so nothing stays loaded.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/uaccess.h>

static unsigned long addr;
module_param(addr, ulong, 0);
static unsigned int expect;
module_param(expect, uint, 0);

static int __init hibsig_init(void)
{
	u32 *p = (u32 *)addr;

	u32 v;

	if (!addr || copy_from_kernel_nofault(&v, p, sizeof(v)))
		return -EINVAL;
	if (v != expect) {
		pr_err("hibsig: value %08x != expect %08x, not touched\n", v, expect);
		return -ESTALE;
	}
	WRITE_ONCE(*p, 0);
	pr_info("hibsig: swsusp_hardware_signature %08x -> 0\n", expect);
	return -ECANCELED;
}
module_init(hibsig_init);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("clear swsusp hardware signature (hibernate test aid)");
