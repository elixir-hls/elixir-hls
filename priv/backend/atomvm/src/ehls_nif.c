/*
 * The AtomVM runtime backend of elixir-hls: the kernels of `--target cpu` (gen/ehls_nif_kernels.c,
 * ehls_nif.h) as NIFs. A kernel's state is a binary the caller keeps and gives back, so the NIFs
 * hold nothing between calls:
 *
 *   hwnif:info(Kernel) -> {InBytes, OutBytes, Levels, StateBytes, MaxIn}
 *   hwnif:init(Kernel) -> State                       the initial state, a binary
 *   hwnif:init(Kernel, Words) -> State                its state words set from a list of integers
 *   hwnif:run(Kernel, State, In, Levels) -> {Out, State1}
 *       In: whole packed elements (EHLS.packed_size/1); Levels: a list of Levels integers.
 *   hwnif:loop(Loop, Regs, X, State, SliceUs) -> {0, Value} | {1, State1}
 *       a loop instance's rounds (below), its registers through the platform's ehls_loop_platform_io().
 *
 * Kernel is the number hw_nif:kernel/1 gives. A call runs to its end and the VM does nothing else
 * meanwhile (a NIF is not preempted), so In is limited to EHLS_NIF_MAX_IN bytes: the caller
 * (EHLS.NIFRun) cuts a longer input into chunks and the VM runs its other processes between
 * them. No hardware here: this builds for any AtomVM platform.
 *
 * The table is gen/ehls_nif_kernels.c, included here: a firmware built without `--target cpu` has none,
 * and then this file is empty (no hwnif NIFs), so every application's build links.
 */
#if __has_include("ehls_nif_kernels.c")
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <context.h>
#include <defaultatoms.h>
#include <globalcontext.h>
#include <intn.h>
#include <memory.h>
#include <nifs.h>
#include <portnifloader.h>
#include <term.h>

#include "ehls_nif.h"

#ifdef EHLS_HOST_TEST
/* host tests only (test/host_shim.c, the NIFs ehls_test:*): bit 0 of ehls_test_mode, the runtime's binary_part/3
   collects (moving the heap) whatever room there is; ehls_test_fail_alloc > 0, that loop set allocation fails at its
   that-th buffer (counting down) */
int ehls_test_mode;
int ehls_test_fail_alloc;
static void *ehls_test_malloc(size_t n)
{
    if (ehls_test_fail_alloc > 0 && --ehls_test_fail_alloc == 0) {
        return NULL;
    }
    return malloc(n);
}
#define EHLS_BINARY_PART_MODE ((ehls_test_mode & 1) ? MEMORY_FORCE_SHRINK : MEMORY_NO_SHRINK)
#define LOOP_MALLOC ehls_test_malloc
#else
#define EHLS_BINARY_PART_MODE MEMORY_NO_SHRINK
#define LOOP_MALLOC malloc
#endif

#include "ehls_nif_module.h"
#include "ehls_nif_kernels.c"

#ifndef EHLS_NIF_MAX_IN
#define EHLS_NIF_MAX_IN 16384
#endif
#define MAX_LEVELS 16

static const struct ehls_nif_kernel *kernel_of(term t)
{
    if (!term_is_integer(t)) {
        return NULL;
    }
    avm_int_t i = term_to_int(t);
    return i >= 0 && i < ehls_nif_count ? &ehls_nif_kernels[i] : NULL;
}

/* an integer's low 64 bits, as two's complement */
static bool low_bits(term t, uint64_t *out)
{
    if (term_is_integer(t)) {
        *out = (uint64_t) (int64_t) term_to_int(t);
        return true;
    }
    /* a big integer (beyond int64) is not a word: its digits are not an int64 box */
    if (term_is_any_integer(t) && !term_is_bigint(t)) {
        *out = (uint64_t) term_maybe_unbox_int64(t);
        return true;
    }
    return false;
}

static term nif_info(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    const struct ehls_nif_kernel *k = kernel_of(argv[0]);
    if (!k) {
        RAISE_ERROR(BADARG_ATOM);
    }
    if (UNLIKELY(memory_ensure_free_with_roots(ctx, TUPLE_SIZE(5), 1, argv, MEMORY_NO_SHRINK) != MEMORY_GC_OK)) {
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    term t = term_alloc_tuple(5, &ctx->heap);
    term_put_tuple_element(t, 0, term_from_int(k->in_bytes));
    term_put_tuple_element(t, 1, term_from_int(k->out_bytes));
    term_put_tuple_element(t, 2, term_from_int(k->nlevels));
    term_put_tuple_element(t, 3, term_from_int(k->state_bytes));
    term_put_tuple_element(t, 4, term_from_int(EHLS_NIF_MAX_IN));
    return t;
}

/* the initial state as a binary; with `words` (a list, or nil) its first state words set from it (each up to 64 bits) */
static term init_state(Context *ctx, term argv[], int nroots, const struct ehls_nif_kernel *k, term words)
{
    void *st = calloc(1, k->state_bytes);
    if (!st) {
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    k->init(st);
    uint64_t *w = (uint64_t *) st; /* the state's words come first in it */
    uint32_t i = 0;
    for (; term_is_nonempty_list(words); words = term_get_list_tail(words), i++) {
        uint64_t v;
        if (i >= k->nstate || !low_bits(term_get_list_head(words), &v)) {
            free(st);
            RAISE_ERROR(BADARG_ATOM);
        }
        w[i] = v; /* the kernel cuts it to the state's width where it uses it */
    }
    if (!term_is_nil(words)) {
        free(st);
        RAISE_ERROR(BADARG_ATOM);
    }
    if (UNLIKELY(memory_ensure_free_with_roots(ctx, term_binary_heap_size(k->state_bytes), nroots, argv, MEMORY_NO_SHRINK) != MEMORY_GC_OK)) {
        free(st);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    term bin = term_create_uninitialized_binary(k->state_bytes, &ctx->heap, ctx->global);
    if (term_is_invalid_term(bin)) {
        /* a refc binary (64 bytes or more) is allocated aside from the heap */
        free(st);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    memcpy((void *) term_binary_data(bin), st, k->state_bytes);
    free(st);
    return bin;
}

static term nif_init(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    const struct ehls_nif_kernel *k = kernel_of(argv[0]);
    if (!k) {
        RAISE_ERROR(BADARG_ATOM);
    }
    return init_state(ctx, argv, 1, k, term_nil());
}

static term nif_init_words(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    VALIDATE_VALUE(argv[1], term_is_list);
    const struct ehls_nif_kernel *k = kernel_of(argv[0]);
    if (!k) {
        RAISE_ERROR(BADARG_ATOM);
    }
    return init_state(ctx, argv, 2, k, argv[1]);
}

static term nif_run(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    const struct ehls_nif_kernel *k = kernel_of(argv[0]);
    VALIDATE_VALUE(argv[1], term_is_binary);
    VALIDATE_VALUE(argv[2], term_is_binary);
    VALIDATE_VALUE(argv[3], term_is_list);
    if (!k || term_binary_size(argv[1]) != k->state_bytes) {
        RAISE_ERROR(BADARG_ATOM);
    }
    size_t len = term_binary_size(argv[2]);
    if (len % k->in_bytes != 0 || len > EHLS_NIF_MAX_IN) {
        RAISE_ERROR(BADARG_ATOM);
    }
    size_t n = len / k->in_bytes;

    uint64_t lv[MAX_LEVELS];
    uint32_t nl = 0;
    term l = argv[3];
    for (; term_is_nonempty_list(l); l = term_get_list_tail(l), nl++) {
        if (nl == MAX_LEVELS || !low_bits(term_get_list_head(l), &lv[nl])) {
            RAISE_ERROR(BADARG_ATOM);
        }
    }
    if (!term_is_nil(l) || nl != k->nlevels) {
        RAISE_ERROR(BADARG_ATOM);
    }

    /* the state is copied (aligned, and the caller's binary stays as it was), the output collected
       aside: the heap may move when the results are made */
    void *st = malloc(k->state_bytes);
    uint8_t *out = malloc(n * k->out_bytes * k->out_max + 1);
    if (!st || !out) {
        free(st);
        free(out);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    memcpy(st, term_binary_data(argv[1]), k->state_bytes);
    size_t got = k->run(st, (const uint8_t *) term_binary_data(argv[2]), n, out, lv);

    size_t need = term_binary_heap_size(got) + term_binary_heap_size(k->state_bytes) + TUPLE_SIZE(2);
    if (UNLIKELY(memory_ensure_free_with_roots(ctx, need, 0, argv, MEMORY_NO_SHRINK) != MEMORY_GC_OK)) {
        free(st);
        free(out);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    term obin = term_create_uninitialized_binary(got, &ctx->heap, ctx->global);
    term sbin = term_create_uninitialized_binary(k->state_bytes, &ctx->heap, ctx->global);
    if (term_is_invalid_term(obin) || term_is_invalid_term(sbin)) {
        /* a refc binary (64 bytes or more) is allocated aside from the heap */
        free(st);
        free(out);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    memcpy((void *) term_binary_data(obin), out, got);
    memcpy((void *) term_binary_data(sbin), st, k->state_bytes);
    free(st);
    free(out);
    term t = term_alloc_tuple(2, &ctx->heap);
    term_put_tuple_element(t, 0, obin);
    term_put_tuple_element(t, 1, sbin);
    return t;
}


/*
 * A loop instance's rounds (ehls_nif.h, struct ehls_nif_loop):
 *
 *   hwnif:loop(Loop, Regs, X, State, SliceUs) -> {0, Value} | {1, State1}
 *       Regs: the numbers of its registers (hw_kernels:reg/2), in its description's order; X its argument, one packed
 *       element; State undefined for the first call (the kernels' initial states, X goes in with the first sample)
 *       or a State1 of {1, State1}. Rounds until the value has an element ({0, its packed bytes}) or for SliceUs
 *       ({1, State1}: called again with it; AtomVM runs its other processes between).
 *
 * The memory of the result is made sure of before the first register is touched: a command written is never
 * lost to an allocation failing after it.
 *
 * A loop's work buffers (struct loop_work, one complete set) are kept between calls, one set per loop number: a call
 * takes the set from its slot (an atomic exchange with NULL) and puts it back once the result has been copied. A call
 * that finds the slot empty (a re-entry, another process meanwhile) allocates a set of its own; whichever set comes
 * back to an empty slot is kept, the other freed. A set is only kept whole. Memory: a loop's set stays allocated once
 * it has run (its states, two temporaries of EHLS_LOOP_MAXE of its widest element, a buffer per variable), a few KB
 * per loop instance at most.
 */
#define EHLS_LOOP_MAXE 16 /* the elements a variable holds in one round */
#define EHLS_LOOP_MAXREGS 64

static size_t align8(size_t n)
{
    return (n + 7) & ~(size_t) 7;
}

static uint64_t get_le(const uint8_t *p, int bytes)
{
    uint64_t v = 0;
    for (int i = 0; i < bytes; i++) {
        v |= (uint64_t) p[i] << (8 * i);
    }
    return v;
}

static void put_le(uint8_t *p, int bytes, uint64_t v)
{
    for (int i = 0; i < bytes; i++) {
        p[i] = (uint8_t) (v >> (8 * i));
    }
}

static uint64_t field_mask(uint64_t v, int width)
{
    return width >= 64 ? v : v & (((uint64_t) 1 << width) - 1);
}

/* a sink's field as its value: a signed one (sbits > 0) extended from its bits, as Elixir has it */
static uint64_t field_value(const uint8_t *el, const struct ehls_loop_field *f)
{
    uint64_t v = get_le(el + f->off, f->bytes);
    if (f->sbits > 0 && f->sbits < 64 && (v >> (f->sbits - 1)) & 1) {
        v |= ~(uint64_t) 0 << f->sbits;
    }
    return v;
}

struct loop_work
{
    const struct ehls_nif_loop *L;
    const struct ehls_loop_io *io;
    uint8_t *st;           /* the kernels' states, each at soff[] */
    size_t sbytes;
    size_t soff[64];
    uint8_t *bufs[32];     /* each variable's elements */
    uint32_t cnt[32];
    uint8_t *tmp[2];
    size_t tmp_bytes;
    uint8_t *out;          /* the value's element */
    uint32_t regs[EHLS_LOOP_MAXREGS];
};

/* 0: the value's first element in out; 1: the slice is over; -1: more elements than a variable holds */
static int loop_rounds(struct loop_work *w, int first, const uint8_t *x, uint8_t *out, uint32_t slice_us)
{
    const struct ehls_nif_loop *L = w->L;
    const struct ehls_loop_io *io = w->io;
    uint32_t t0 = io->cycles();
    uint32_t slice = slice_us * io->cycles_per_us;

    for (;;) {
        for (int v = 0; v < L->nvars; v++) {
            w->cnt[v] = 0;
        }
        if (first) {
            memcpy(w->bufs[L->arg], x, L->var_bytes[L->arg]);
            w->cnt[L->arg] = 1;
            first = 0;
        }
        uint8_t *p = w->bufs[L->poll];
        for (int i = 0; i < L->npoll; i++) {
            const struct ehls_loop_field *f = &L->poll_fields[i];
            uint64_t v = f->reg < 0 ? io->now_ms() : io->read(w->regs[f->reg]);
            put_le(p + f->off, f->bytes, field_mask(v, f->width));
        }
        w->cnt[L->poll] = 1;

        for (int o = 0; o < L->nops; o++) {
            const struct ehls_loop_op *op = &L->ops[o];
            if (op->op == EHLS_LOOP_STAGES) {
                const uint8_t *src = w->bufs[op->var];
                size_t n = w->cnt[op->var];
                int t = 0;
                for (int s = op->first; s < op->first + op->n && n > 0; s++) {
                    const struct ehls_nif_kernel *k = &ehls_nif_kernels[L->stages[s].kernel];
                    if (n * k->out_bytes * k->out_max > w->tmp_bytes) {
                        return -1;
                    }
                    size_t got = k->run(w->st + w->soff[s], src, n, w->tmp[t], NULL);
                    n = got / k->out_bytes;
                    src = w->tmp[t];
                    t ^= 1;
                }
                if (n > EHLS_LOOP_MAXE) {
                    return -1;
                }
                memmove(w->bufs[op->out], src, n * L->var_bytes[op->out]);
                w->cnt[op->out] = n;
            } else if (op->op == EHLS_LOOP_MERGE) {
                size_t n = 0;
                size_t vb = L->var_bytes[op->out];
                for (int i = op->first; i < op->first + op->n; i++) {
                    int v = L->merge_ins[i];
                    if (n + w->cnt[v] > EHLS_LOOP_MAXE) {
                        return -1;
                    }
                    memcpy(w->bufs[op->out] + n * vb, w->bufs[v], w->cnt[v] * vb);
                    n += w->cnt[v];
                }
                w->cnt[op->out] = n;
            } else if (op->op == EHLS_LOOP_SINK) {
                size_t vb = L->var_bytes[op->var];
                for (uint32_t e = 0; e < w->cnt[op->var]; e++) {
                    const uint8_t *el = w->bufs[op->var] + e * vb;
                    for (int i = op->first; i < op->first + op->n; i++) {
                        const struct ehls_loop_field *f = &L->sink_fields[i];
                        io->write(w->regs[f->reg], (uint32_t) field_mask(field_value(el, f), f->width));
                    }
                }
            }
        }

        if (w->cnt[L->value] > 0) {
            memcpy(out, w->bufs[L->value], L->var_bytes[L->value]);
            return 0;
        }
        if ((uint32_t) (io->cycles() - t0) >= slice) {
            return 1;
        }
    }
}

static void loop_free(struct loop_work *w)
{
    if (!w) {
        return;
    }
    free(w->st);
    for (int v = 0; v < w->L->nvars; v++) {
        free(w->bufs[v]);
    }
    free(w->tmp[0]);
    free(w->tmp[1]);
    free(w->out);
    free(w);
}

/* a complete set of work buffers for loop L, or NULL (nothing kept of a partial one) */
static struct loop_work *loop_alloc(const struct ehls_nif_loop *L)
{
    struct loop_work *w = calloc(1, sizeof(struct loop_work));
    if (!w) {
        return NULL;
    }
    w->L = L;
    size_t sbytes = 0;
    size_t maxb = 8;
    for (int s = 0; s < L->nstages; s++) {
        const struct ehls_nif_kernel *k = &ehls_nif_kernels[L->stages[s].kernel];
        w->soff[s] = sbytes;
        sbytes += align8(k->state_bytes);
        if (k->out_bytes * k->out_max > maxb) {
            maxb = k->out_bytes * k->out_max;
        }
    }
    w->sbytes = sbytes ? sbytes : 8;
    for (int v = 0; v < L->nvars; v++) {
        if (L->var_bytes[v] > maxb) {
            maxb = L->var_bytes[v];
        }
    }
    w->tmp_bytes = EHLS_LOOP_MAXE * maxb;
    w->st = LOOP_MALLOC(w->sbytes);
    w->tmp[0] = LOOP_MALLOC(w->tmp_bytes);
    w->tmp[1] = LOOP_MALLOC(w->tmp_bytes);
    w->out = LOOP_MALLOC(L->var_bytes[L->value] + 1);
    int ok = w->st && w->tmp[0] && w->tmp[1] && w->out;
    for (int v = 0; v < L->nvars; v++) {
        w->bufs[v] = LOOP_MALLOC(EHLS_LOOP_MAXE * L->var_bytes[v] + 1);
        ok = ok && w->bufs[v];
    }
    if (!ok) {
        loop_free(w);
        return NULL;
    }
    return w;
}

/* the slots of the kept sets, one per loop number (allocated once); NULL: none (each call then has its own set) */
static struct loop_work **loop_slots;

static struct loop_work **loop_slot(avm_int_t li)
{
    struct loop_work **slots = __atomic_load_n(&loop_slots, __ATOMIC_ACQUIRE);
    if (!slots) {
        struct loop_work **fresh = calloc(ehls_nif_loop_count, sizeof(struct loop_work *));
        if (!fresh) {
            return NULL;
        }
        struct loop_work **expected = NULL;
        if (__atomic_compare_exchange_n(&loop_slots, &expected, fresh, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            slots = fresh;
        } else {
            free(fresh);
            slots = expected;
        }
    }
    return &slots[li];
}

/* the set back into its slot if that is empty, else freed */
static void loop_release(struct loop_work **slot, struct loop_work *w)
{
    struct loop_work *expected = NULL;
    if (slot && __atomic_compare_exchange_n(slot, &expected, w, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        return;
    }
    loop_free(w);
}

static term nif_loop(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    const struct ehls_loop_io *io = ehls_loop_platform_io ? ehls_loop_platform_io() : NULL;
    VALIDATE_VALUE(argv[0], term_is_integer);
    VALIDATE_VALUE(argv[1], term_is_list);
    VALIDATE_VALUE(argv[2], term_is_binary);
    VALIDATE_VALUE(argv[4], term_is_integer);
    avm_int_t li = term_to_int(argv[0]);
    if (!io || li < 0 || li >= ehls_nif_loop_count) {
        RAISE_ERROR(BADARG_ATOM);
    }
    const struct ehls_nif_loop *L = &ehls_nif_loops[li];
    if (L->nvars > 32 || L->nstages > 64 || L->nregs > EHLS_LOOP_MAXREGS || term_binary_size(argv[2]) != L->var_bytes[L->arg]) {
        RAISE_ERROR(BADARG_ATOM);
    }
    avm_int_t slice_us = term_to_int(argv[4]);
    if (slice_us <= 0) {
        RAISE_ERROR(BADARG_ATOM);
    }

    struct loop_work **slot = loop_slot(li);
    struct loop_work *w = slot ? __atomic_exchange_n(slot, NULL, __ATOMIC_ACQ_REL) : NULL;
    if (!w) {
        w = loop_alloc(L);
        if (!w) {
            RAISE_ERROR(OUT_OF_MEMORY_ATOM);
        }
    }
    w->io = io;

    uint32_t nr = 0;
    term l = argv[1];
    for (; term_is_nonempty_list(l); l = term_get_list_tail(l), nr++) {
        term h = term_get_list_head(l);
        if (nr == L->nregs || !term_is_integer(h) || term_to_int(h) < 0 || (uint32_t) term_to_int(h) >= io->nregs) {
            loop_release(slot, w);
            RAISE_ERROR(BADARG_ATOM);
        }
        w->regs[nr] = (uint32_t) term_to_int(h);
    }
    if (!term_is_nil(l) || nr != L->nregs) {
        loop_release(slot, w);
        RAISE_ERROR(BADARG_ATOM);
    }

    size_t sbytes = w->sbytes;
    int first = term_is_atom(argv[3]);
    if (!first && !(term_is_binary(argv[3]) && term_binary_size(argv[3]) == sbytes)) {
        loop_release(slot, w);
        RAISE_ERROR(BADARG_ATOM);
    }

    /* the result before any register is touched: both binaries it may be (the answer, the state) and its tuple, so
       that nothing can fail once a command has been written */
    size_t vbytes = L->var_bytes[L->value];
    size_t need = term_binary_heap_size(sbytes) + term_binary_heap_size(vbytes) + TUPLE_SIZE(2);
    if (UNLIKELY(memory_ensure_free_with_roots(ctx, need, 5, argv, MEMORY_NO_SHRINK) != MEMORY_GC_OK)) {
        loop_release(slot, w);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    term vbin = term_create_uninitialized_binary(vbytes, &ctx->heap, ctx->global);
    term sbin = term_create_uninitialized_binary(sbytes, &ctx->heap, ctx->global);
    if (term_is_invalid_term(vbin) || term_is_invalid_term(sbin)) {
        loop_release(slot, w);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    term t = term_alloc_tuple(2, &ctx->heap);

    if (first) {
        /* the kernels' initial states, from zero (padding included: the state binary is all of it) */
        memset(w->st, 0, sbytes);
        for (int s = 0; s < L->nstages; s++) {
            const struct ehls_loop_stage *ls = &L->stages[s];
            ehls_nif_kernels[ls->kernel].init(w->st + w->soff[s]);
            if (ls->nwords) {
                memcpy(w->st + w->soff[s], ls->words, ls->nwords * sizeof(uint64_t));
            }
        }
    } else {
        memcpy(w->st, term_binary_data(argv[3]), sbytes);
    }

    int r = loop_rounds(w, first, (const uint8_t *) term_binary_data(argv[2]), w->out, (uint32_t) slice_us);
    if (r < 0) {
        loop_release(slot, w);
        RAISE_ERROR(BADARG_ATOM);
    }
    term bin = r == 0 ? vbin : sbin;
    memcpy((void *) term_binary_data(bin), r == 0 ? w->out : w->st, r == 0 ? vbytes : sbytes);
    loop_release(slot, w);
    term_put_tuple_element(t, 0, term_from_int(r));
    term_put_tuple_element(t, 1, bin);
    return t;
}

#ifdef EHLS_HOST_TEST
/* host tests only: a loop's kept set taken out of its slot (the slot empty, as in a re-entry) and put back; whether
   the slot holds one */
struct loop_work *ehls_test_slot_take(int li)
{
    struct loop_work **slot = loop_slot(li);
    return slot ? __atomic_exchange_n(slot, NULL, __ATOMIC_ACQ_REL) : NULL;
}

void ehls_test_slot_put(int li, struct loop_work *w)
{
    loop_release(loop_slot(li), w);
}

int ehls_test_slot_kept(int li)
{
    struct loop_work **slot = loop_slot(li);
    return slot && __atomic_load_n(slot, __ATOMIC_ACQUIRE) != NULL;
}
#endif

static const struct Nif loop_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_loop };

static const struct Nif info_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_info };
static const struct Nif init_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_init };
static const struct Nif init_words_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_init_words };
static const struct Nif run_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_run };

static const struct Nif *hwnif_get_nif(const char *nifname)
{
    if (strcmp("hwnif:info/1", nifname) == 0) {
        return &info_nif;
    }
    if (strcmp("hwnif:init/1", nifname) == 0) {
        return &init_nif;
    }
    if (strcmp("hwnif:init/2", nifname) == 0) {
        return &init_words_nif;
    }
    if (strcmp("hwnif:run/4", nifname) == 0) {
        return &run_nif;
    }
    if (strcmp("hwnif:loop/5", nifname) == 0) {
        return &loop_nif;
    }
    if (strcmp("hwnif:server/3", nifname) == 0) {
        return &server_nif;
    }
    if (strcmp("hwnif:server_resume/2", nifname) == 0) {
        return &server_resume_nif;
    }
    if (strcmp("hwnif:server_raise/3", nifname) == 0) {
        return &server_raise_nif;
    }
    return NULL;
}

REGISTER_NIF_COLLECTION(hwnif, NULL, NULL, hwnif_get_nif)

#endif
