// coi_runtime.c — C side of the guest runtime.

#include "include/coi_runtime.h"

#include <mach/mach.h>
#include <mach/mach_vm.h>

uint8_t *coi_guest_base = NULL;

int coi_query_protection(const void *address)
{
    mach_vm_address_t region = (mach_vm_address_t)(uintptr_t)address;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t result = mach_vm_region(mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64,
                                          (vm_region_info_t)&info, &count, &object);
    if (result != KERN_SUCCESS || region > (mach_vm_address_t)(uintptr_t)address) {
        return -1; // not mapped: mach_vm_region returned the next region above the address
    }
    return info.protection;
}
