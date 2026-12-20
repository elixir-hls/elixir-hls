/*
 * The kernels of `mix ehls.compile --target cpu` as the AtomVM NIF sees them: one table, written by
 * the runtime backend (gen/ehls_nif_kernels.c) from the C of EHLS.NIF. No AtomVM here, so the
 * table and the kernels build and run on the host too.
 */
#ifndef EHLS_NIF_H
#define EHLS_NIF_H

#include <stddef.h>
#include <stdint.h>

struct ehls_nif_kernel
{
    const char *name;          /* "Module.function" */
    uint32_t in_bytes;         /* one element in, packed */
    uint32_t out_bytes;        /* one element out, packed */
    uint32_t nlevels;          /* the level arguments after the stream */
    uint32_t nstate;           /* its state words: the first uint64_t's of the state */
    uint32_t state_bytes;      /* sizeof the kernel's state (its words and memory space) */
    uint32_t out_max;          /* the elements out for one in, at most (an output list's bound, else 1): a run's
                                  output buffer is n * out_bytes * out_max bytes, so a large bound wants small runs */
    void (*init)(void *state);
    size_t (*run)(void *state, const uint8_t *in, size_t n, uint8_t *out, const uint64_t *levels);
};

extern const struct ehls_nif_kernel ehls_nif_kernels[];
extern const int ehls_nif_count;

/* A free-running cycle counter from the platform (hwstream_nif.c on Zephyr; a model in host tests): the C of the
   modules placed with use EHLS, on: :nif counts its slices with it */
struct ehls_platform_clock
{
    uint32_t (*cycles)(void);    /* 32 bits, wrapping */
    uint32_t cycles_per_us;
};

/* defined by a platform that counts cycles; without it the C is not sliced */
const struct ehls_platform_clock *ehls_platform_clock(void) __attribute__((weak));

#endif
