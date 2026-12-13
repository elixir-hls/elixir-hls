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

/*
 * A loop instance (an instance with poll, EHLS.CpuLoop) as C: its description, from its .loop file. Variables
 * hold packed elements of one type each (var_bytes an element); the argument's and the poll's are set each round,
 * then the operations run in order:
 *   STAGES  var -> out through the kernels stages[first .. first + n) (each element on to the next kernel)
 *   MERGE   merge_ins[first .. first + n) appended into out
 *   SINK    each element of var: the fields sink_fields[first .. first + n) written into their registers
 * The value's first element ends the call. A field: its offset and bytes in the element, its register (an index
 * into the call's register numbers; -1 in the poll: the time in ms) and width. The generator bounds every count
 * (EHLS.NIF.registry/1): at most 32 variables, 255 operations, 64 stages and registers, and the elements of a
 * variable in one round (EHLS_LOOP_MAXE, 16) from the kernels' output bounds.
 */
struct ehls_loop_field
{
    uint16_t off;
    uint8_t bytes;
    uint8_t width;         /* the register's */
    int16_t reg;
    uint8_t sbits;         /* a signed field's bits (sign-extended before the register's width), 0 unsigned */
};

struct ehls_loop_stage
{
    uint16_t kernel;       /* in ehls_nif_kernels */
    uint16_t nwords;       /* its initial state words (0: the kernel's own) */
    const uint64_t *words;
};

enum { EHLS_LOOP_STAGES = 1, EHLS_LOOP_MERGE = 2, EHLS_LOOP_SINK = 3 };

struct ehls_loop_op
{
    uint8_t op;
    uint8_t var;
    uint8_t out;
    uint16_t first;
    uint16_t n;
};

struct ehls_nif_loop
{
    const char *name;      /* "Module.instance" */
    uint8_t nvars;
    const uint16_t *var_bytes;
    uint8_t arg, poll, value;
    uint8_t npoll;
    const struct ehls_loop_field *poll_fields;
    uint8_t nops;
    const struct ehls_loop_op *ops;
    uint16_t nstages;
    const struct ehls_loop_stage *stages;
    const uint8_t *merge_ins;
    const struct ehls_loop_field *sink_fields;
    uint8_t nregs;
};

extern const struct ehls_nif_loop ehls_nif_loops[];
extern const int ehls_nif_loop_count;

/* The registers and the time of a loop, from the platform (hwstream_nif.c on Zephyr; a model in host tests) */
struct ehls_loop_io
{
    uint32_t (*read)(uint32_t reg);
    void (*write)(uint32_t reg, uint32_t value);
    uint32_t (*now_ms)(void);    /* the time a poll reads, ms (32 bits, wrapping) */
    uint32_t (*cycles)(void);    /* a free-running counter for the slices (32 bits, wrapping) */
    uint32_t cycles_per_us;
    uint32_t nregs;              /* the registers it knows: a number past them is an error */
};

/* defined by a platform that has registers; a firmware without one has no loop NIF to run (badarg) */
const struct ehls_loop_io *ehls_loop_platform_io(void) __attribute__((weak));

#endif
