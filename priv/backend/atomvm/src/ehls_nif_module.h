/*
 * The runtime of the modules placed as C (`use EHLS, on: :nif`, EHLS.NIF.Module): included by ehls_nif.c before the
 * generated code (gen/ehls_nif_kernels.c, EHLS.NIF.Module.C), which defines the functions, their atoms and the entries.
 *
 *   hwnif:server(Mod, Fun, Args) -> {done, Value} | {more, Cont} | {call, M, F, A, Cont} | {raise, Class, Reason}
 *   hwnif:server_resume(Cont, Value) -> the same      Value: the call-out's value (or anything after more)
 *   hwnif:server_raise(Cont, Class, Reason) -> the same   the call-out raised: the C goes on with that exception
 *
 * Every value is an Erlang term. A function's terms are its frame, slots on the process's stack, so that a
 * collection (an allocation here, or in a BIF / NIF called) sees and moves them; a slot is read again after
 * anything that may collect. A frame is found by its depth from the stack's base (fo: the depth below its last
 * slot), which a collection does not change. At a stop (a call-out, the slice over), the frames from the entry's
 * down are copied into the continuation, a tuple, and popped; going on, they are pushed back and each function
 * goes on from the place its header names.
 */
#ifndef EHLS_NIF_MODULE_H
#define EHLS_NIF_MODULE_H

#include <stdio.h>

#include <bif.h>
#include <dictionary.h>
#include <list.h>
#include <atom_table.h>
#include <exportedfunction.h>
#include <smp.h>
#ifndef AVM_NO_SMP
#include <stdatomic.h>
#endif

#define EHLS_OK 0
#define EHLS_EXC 1
#define EHLS_SUSPEND 2
/* a direct call's end: a call-out asked for in the root frame (EHLS.NIF.Module.direct_end/2) */
#define EHLS_CALLOUT 3
#define EHLS_SKIP 4

/* the root frame: below the entry's, for the exception, the call-out asked for, the value given back */
enum { R_CLASS = 0, R_REASON, R_M, R_F, R_A, R_OUTCOME, R_RET, R_SIZE };

struct ehls_run
{
    Context *ctx;
    size_t root;          /* the root frame's depth */
    int callout;          /* a stop is a call-out (else the slice) */
    int raised;           /* resumed with the call-out's exception (ROOT(R_CLASS), ROOT(R_REASON)) */
    int slicing;
    uint32_t t0, slice;   /* cycles */
};

#define SL(fo, i) (context_stack_base(r->ctx)[(ptrdiff_t) (i) - (ptrdiff_t) (fo)])
#define ROOT(i) SL(r->root, (i))

struct ehls_nif_module_entry
{
    int mod, fun;          /* atoms */
    int arity;
    int (*fn)(struct ehls_run *r, size_t fo, int rs, term *ret);
    int frame;
    uint32_t slice_us;     /* the module's own slice (use EHLS, on: :nif, slice_ms:), 0: the build's */
};

extern const struct ehls_nif_module_entry ehls_nif_module_entries[];
extern const int ehls_nif_module_entry_count;
extern const int ehls_nif_module_atom_count;
extern term ehls_nif_module_atoms[];
extern const char *const ehls_nif_module_atom_names[];
extern const uint32_t ehls_nif_module_slice_us;

/* A server called directly from the C (GenServer.call on a placed server, EHLS.NIF.Module): its state held here, in a
   heap of its own, copied onto the heap of the process that runs a callback, one process at a time (the holder). */
struct ehls_store
{
    term owner;           /* the server's process (its init), 0 none */
    term holder;          /* the process in a callback or a direct call, 0 none */
    int has;              /* a state is held */
    int stopping;         /* the server ending (a stop, an exception): its state kept for its terminate/2 only */
    int waiting;          /* the server's own callback waiting for the store (held by a direct call) */
    Heap heap;
    term state;
};

extern struct ehls_store ehls_nif_module_stores[];
extern const int ehls_nif_module_store_count;

/* the runtime's own atoms */
static struct
{
    term done, more, call, raise, badmap, badkey, function_clause, badarg;
    term genserver, infinity, calling_self, nocatch, reply, noreply, stop, ok, held, nif_module, direct_end, unexpected_reply, held_wait, dstop, caller_down;
    int ready;
} ehls_rt;
#define EHLS_RT(a) (ehls_rt.a)

/* an operand a helper reads after it may collect: a slot of the frame, or an immediate */
struct ehls_op
{
    int slot;   /* -1: imm */
    term imm;
};
#define EHLS_SLOT(s) ((struct ehls_op) { (s), 0 })
#define EHLS_IMM(t) ((struct ehls_op) { -1, (t) })

static inline term ehls_get(struct ehls_run *r, size_t fo, struct ehls_op o)
{
    return o.slot >= 0 ? SL(fo, o.slot) : o.imm;
}

/* ---- memory and the stack */

/* the mode of the runtime's binary_part/3 ensure (host tests force a collection) */
#ifndef EHLS_BINARY_PART_MODE
#define EHLS_BINARY_PART_MODE MEMORY_NO_SHRINK
#endif

/* The heap words an entry asks for beyond its frames, if it can have them: room for the entry's own small allocations,
   so that a resume does not start with a collection. Best effort: without it the entry asks for its frames alone. */
#ifndef EHLS_HEADROOM
#define EHLS_HEADROOM 2000
#endif

/* Every ensure of the runtime is MEMORY_NO_SHRINK: a process that has just grown its heap finds most of it free, and
   AtomVM's shrinking ensures (MEMORY_CAN_SHRINK) then collect on every call. The BEAM's own collections still shrink. */
static inline int ehls_ensure(struct ehls_run *r, size_t n)
{
    return memory_ensure_free_with_roots(r->ctx, n, 0, NULL, MEMORY_NO_SHRINK) == MEMORY_GC_OK;
}

static inline size_t ehls_depth(Context *ctx)
{
    return context_stack_base(ctx) - ctx->e;
}

static int ehls_push(struct ehls_run *r, size_t n)
{
    Context *ctx = r->ctx;
    if (memory_ensure_free_with_roots(ctx, n, 0, NULL, MEMORY_NO_SHRINK) != MEMORY_GC_OK) {
        return 0;
    }
    ctx->e -= n;
    for (size_t i = 0; i < n; i++) {
        ctx->e[i] = term_nil();
    }
    return 1;
}

static inline void ehls_pop(struct ehls_run *r, size_t n)
{
    r->ctx->e += n;
}

/* ---- exceptions: class and reason in the root frame */

static int ehls_raise_class(struct ehls_run *r, term class, term reason)
{
    ROOT(R_CLASS) = class;
    ROOT(R_REASON) = reason;
    return EHLS_EXC;
}

static int ehls_raise(struct ehls_run *r, term reason)
{
    return ehls_raise_class(r, ERROR_ATOM, reason);
}

static int ehls_oom(struct ehls_run *r)
{
    return ehls_raise(r, OUT_OF_MEMORY_ATOM);
}

static int ehls_bad_resume(struct ehls_run *r)
{
    return ehls_raise(r, EHLS_RT(badarg));
}

/* a BIF's / NIF's exception, taken from the context */
static int ehls_take_exc(struct ehls_run *r)
{
    Context *ctx = r->ctx;
    term class = context_exception_class(ctx);
    term reason = ctx->exception_reason;
    context_clear_exception(ctx);
    return ehls_raise_class(r, class, reason);
}

static inline void ehls_clear_exc(struct ehls_run *r)
{
    UNUSED(r);
}

/* {Tag, X}: an error reason made here */
static int ehls_raise2(struct ehls_run *r, term tag, struct ehls_op x, size_t fo)
{
    if (!ehls_ensure(r, TUPLE_SIZE(2))) {
        return ehls_oom(r);
    }
    term t = term_alloc_tuple(2, &r->ctx->heap);
    term_put_tuple_element(t, 0, tag);
    term_put_tuple_element(t, 1, ehls_get(r, fo, x));
    return ehls_raise(r, t);
}

/* ---- the slice */

static inline int ehls_slice_over(struct ehls_run *r)
{
    if (!r->slicing) {
        return 0;
    }
    const struct ehls_loop_io *io = ehls_loop_platform_io();
    return (uint32_t) (io->cycles() - r->t0) >= r->slice;
}

/* ---- equality (exact) */

static inline int ehls_immediate(term t)
{
    return (t & TERM_PRIMARY_MASK) == TERM_PRIMARY_IMMED;
}

/* the depth of tuples ehls_exact goes into itself; below it, term_compare */
#define EHLS_EXACT_DEPTH 8

/*
 * a =:= b without an order: 1 equal, 0 not, -1 term_compare could not allocate. AtomVM's term_compare orders two
 * atoms by their names (through the atom table), which equality does not need: an immediate (atoms are only
 * immediate) is equal to nothing but its own word. Tuples go element by element; anything else boxed (and a boxed
 * term against an immediate that is not an atom: an integer against a float) through term_compare, exact.
 */
static int ehls_exact(term a, term b, GlobalContext *glb, int depth)
{
    if (a == b) {
        return 1;
    }
    if (ehls_immediate(a) && ehls_immediate(b)) {
        return 0;
    }
    if (term_is_atom(a) || term_is_atom(b)) {
        return 0;
    }
    if (depth < EHLS_EXACT_DEPTH && term_is_tuple(a) && term_is_tuple(b)) {
        int n = term_get_tuple_arity(a);
        if (n != term_get_tuple_arity(b)) {
            return 0;
        }
        for (int i = 0; i < n; i++) {
            int e = ehls_exact(term_get_tuple_element(a, i), term_get_tuple_element(b, i), glb, depth + 1);
            if (e != 1) {
                return e;
            }
        }
        return 1;
    }
    TermCompareResult c = term_compare(a, b, TermCompareExact, glb);
    return c == TermEquals ? 1 : c == TermCompareMemoryAllocFail ? -1 : 0;
}

static int ehls_eq(struct ehls_run *r, term a, term b)
{
    return ehls_exact(a, b, r->ctx->global, 0) == 1;
}

/* ---- BIFs and NIFs of the runtime, by name */

struct ehls_site
{
    const char *mfa;
    int kind;               /* 0 not looked up, 1 BIF, 2 GC BIF, 3 NIF, 4 none (a call-out), 5.. the runtime's natives */
    const void *fn;
};

enum { EHLS_NATIVE_BINARY_PART = 5, EHLS_NATIVE_GET = 6 };

static void ehls_lookup(const char *mfa, int *kind, const void **fn)
{
    /* the runtime's own for BIFs that cost on the board: binary_part/3 (its ensure shrinks), get/1 (its comparison) */
    int native = strcmp(mfa, "erlang:binary_part/3") == 0 ? EHLS_NATIVE_BINARY_PART
        : strcmp(mfa, "erlang:get/1") == 0                ? EHLS_NATIVE_GET
                                                          : 0;
    if (native) {
        *kind = native;
        *fn = bif_registry_get_handler(mfa);
        return;
    }
    const struct ExportedFunction *bif = bif_registry_get_handler(mfa);
    if (bif) {
        *kind = bif->type == GCBIFFunctionType ? 2 : 1;
        *fn = bif;
        return;
    }
    const struct Nif *nif = nifs_get(mfa);
    if (nif) {
        *kind = 3;
        *fn = nif;
        return;
    }
    *kind = 4;
    *fn = NULL;
}

/*
 * erlang:binary_part/3 as the BIF has it, with a MEMORY_NO_SHRINK ensure. The arguments are checked before anything
 * is allocated; anything the BIF would not slice goes to the BIF, which raises as it does (before any collection).
 * EHLS_OK with *out, EHLS_EXC, or -1: the BIF's turn.
 */
static int ehls_binary_part(struct ehls_run *r, term bin, term pos, term len, term *out)
{
    Context *ctx = r->ctx;
    BinaryPosLen slice;
    if (!term_is_binary(bin) || !term_is_integer(pos) || !term_is_integer(len)
        || !term_normalize_binary_pos_len(bin, term_to_int(pos), term_to_int(len), &slice)) {
        return -1;
    }
    ctx->x[0] = bin;
    if (memory_ensure_free_with_roots(ctx, term_sub_binary_heap_size(bin, slice.len), 1, ctx->x, EHLS_BINARY_PART_MODE) != MEMORY_GC_OK) {
        return ehls_oom(r);
    }
    *out = term_maybe_create_sub_binary(ctx->x[0], slice.pos, slice.len, &ctx->heap, ctx->global);
    return EHLS_OK;
}

/* erlang:get/1: the process dictionary searched with ehls_exact */
static int ehls_dict_get(struct ehls_run *r, term key, term *out)
{
    Context *ctx = r->ctx;
    struct ListHead *item;
    LIST_FOR_EACH (item, &ctx->dictionary) {
        struct DictEntry *entry = GET_LIST_ENTRY(item, struct DictEntry, head);
        int e = ehls_exact(entry->key, key, ctx->global, 0);
        if (e < 0) {
            return ehls_oom(r);
        }
        if (e) {
            *out = entry->value;
            return EHLS_OK;
        }
    }
    *out = UNDEFINED_ATOM;
    return EHLS_OK;
}

/* EHLS_OK with *out, EHLS_EXC, or -1: not one (a call-out) */
static int ehls_invoke(struct ehls_run *r, int kind, const void *fn, int argc, term *a, term *out)
{
    Context *ctx = r->ctx;
    term v;
    switch (kind) {
        case EHLS_NATIVE_BINARY_PART: {
            int rc = argc == 3 ? ehls_binary_part(r, a[0], a[1], a[2], out) : -1;
            if (rc != -1) {
                return rc;
            }
            /* not a slice: the BIF raises */
            const struct GCBif *b = (const struct GCBif *) fn;
            if (!b || argc != 3) {
                return -1;
            }
            v = b->gcbif3_ptr(ctx, 0, 0, a[0], a[1], a[2]);
            break;
        }
        case EHLS_NATIVE_GET:
            return argc == 1 ? ehls_dict_get(r, a[0], out) : -1;
        case 1: {
            const struct Bif *b = (const struct Bif *) fn;
            switch (argc) {
                case 0: v = b->bif0_ptr(ctx); break;
                case 1: v = b->bif1_ptr(ctx, 0, a[0]); break;
                case 2: v = b->bif2_ptr(ctx, 0, a[0], a[1]); break;
                case 3: v = b->bif3_ptr(ctx, 0, a[0], a[1], a[2]); break;
                default: return -1;
            }
            break;
        }
        case 2: {
            const struct GCBif *b = (const struct GCBif *) fn;
            switch (argc) {
                case 1: v = b->gcbif1_ptr(ctx, 0, 0, a[0]); break;
                case 2: v = b->gcbif2_ptr(ctx, 0, 0, a[0], a[1]); break;
                case 3: v = b->gcbif3_ptr(ctx, 0, 0, a[0], a[1], a[2]); break;
                default: return -1;
            }
            break;
        }
        case 3: {
            const struct Nif *n = (const struct Nif *) fn;
            if (argc > MAX_REG) {
                return -1;
            }
            for (int i = 0; i < argc; i++) {
                ctx->x[i] = a[i];
            }
            v = n->nif_ptr(ctx, argc, ctx->x);
            break;
        }
        default:
            return -1;
    }
    if (term_is_invalid_term(v)) {
        if (context_has_pending_exception(ctx)) {
            return ehls_take_exc(r);
        }
        /* a NIF that wants the VM (a trap): done by the BEAM instead */
        return -1;
    }
    *out = v;
    return EHLS_OK;
}

static int ehls_ext(struct ehls_run *r, struct ehls_site *s, int argc, term *a, term *out)
{
    if (!s->kind) {
        ehls_lookup(s->mfa, &s->kind, &s->fn);
    }
    return ehls_invoke(r, s->kind, s->fn, argc, a, out);
}

/* on a module held in a term: the last module's lookup kept */
struct ehls_vsite
{
    term mod;
    int kind;
    const void *fn;
};

static int ehls_ext_var(struct ehls_run *r, struct ehls_vsite *s, term mod, term fun, int argc, term *a, term *out)
{
    if (!term_is_atom(mod)) {
        return -1;
    }
    if (s->mod != mod || !s->kind) {
        char mfa[160];
        size_t ml, fl;
        GlobalContext *glb = r->ctx->global;
        const uint8_t *ms = atom_table_get_atom_string(glb->atom_table, term_to_atom_index(mod), &ml);
        const uint8_t *fs = atom_table_get_atom_string(glb->atom_table, term_to_atom_index(fun), &fl);
        if (!ms || !fs || ml + fl + 8 > sizeof(mfa)) {
            return -1;
        }
        memcpy(mfa, ms, ml);
        mfa[ml] = ':';
        memcpy(mfa + ml + 1, fs, fl);
        snprintf(mfa + ml + 1 + fl, sizeof(mfa) - ml - 1 - fl, "/%d", argc);
        ehls_lookup(mfa, &s->kind, &s->fn);
        s->mod = mod;
    }
    return ehls_invoke(r, s->kind, s->fn, argc, a, out);
}

/* ---- maps */

/* a key's position in m: an immediate key by its word (ehls_exact: equal only to itself), without term_compare, which
   orders atoms by their names; a boxed key through term_find_map_pos */
static int ehls_map_pos(term m, term k, GlobalContext *glb)
{
    if (!ehls_immediate(k)) {
        return term_find_map_pos(m, k, glb);
    }
    term keys = term_get_map_keys(m);
    int n = term_get_tuple_arity(keys);
    for (int i = 0; i < n; i++) {
        if (term_get_tuple_element(keys, i) == k) {
            return i;
        }
    }
    return TERM_MAP_NOT_FOUND;
}

/* m with k => v (exact: k must be there) into slot d */
static int ehls_map_put(struct ehls_run *r, size_t fo, int d, struct ehls_op mo, struct ehls_op ko, struct ehls_op vo, int exact)
{
    Context *ctx = r->ctx;
    GlobalContext *glb = ctx->global;
    term m = ehls_get(r, fo, mo);
    if (!term_is_map(m)) {
        return ehls_raise2(r, EHLS_RT(badmap), mo, fo);
    }
    int pos = ehls_map_pos(m, ehls_get(r, fo, ko), glb);
    if (pos == TERM_MAP_MEMORY_ALLOC_FAIL) {
        return ehls_oom(r);
    }
    if (pos == TERM_MAP_NOT_FOUND && exact) {
        return ehls_raise2(r, EHLS_RT(badkey), ko, fo);
    }
    size_t size = term_get_map_size(m);
    int found = pos != TERM_MAP_NOT_FOUND;
    size_t n = found ? size : size + 1;
    if (!ehls_ensure(r, term_map_size_in_terms_maybe_shared(n, found))) {
        return ehls_oom(r);
    }
    m = ehls_get(r, fo, mo);
    term k = ehls_get(r, fo, ko);
    term v = ehls_get(r, fo, vo);
    term nm;
    if (found) {
        nm = term_alloc_map_maybe_shared(n, term_get_map_keys(m), &ctx->heap);
        for (size_t i = 0; i < size; i++) {
            term_set_map_assoc(nm, i, term_get_map_key(m, i), (int) i == pos ? v : term_get_map_value(m, i));
        }
    } else {
        nm = term_alloc_map(n, &ctx->heap);
        size_t j = 0;
        int put = 0;
        for (size_t i = 0; i < size; i++) {
            term key = term_get_map_key(m, i);
            if (!put) {
                TermCompareResult c = term_compare(key, k, TermCompareExact, glb);
                if (c == TermCompareMemoryAllocFail) {
                    return ehls_oom(r);
                }
                if (c == TermGreaterThan) {
                    term_set_map_assoc(nm, j++, k, v);
                    put = 1;
                }
            }
            term_set_map_assoc(nm, j++, key, term_get_map_value(m, i));
        }
        if (!put) {
            term_set_map_assoc(nm, j++, k, v);
        }
    }
    SL(fo, d) = nm;
    return EHLS_OK;
}

/* a key's value into d: 1, not there: 0, -1 memory */
static int ehls_map_find(struct ehls_run *r, size_t fo, int d, term m, term k)
{
    int pos = ehls_map_pos(m, k, r->ctx->global);
    if (pos == TERM_MAP_MEMORY_ALLOC_FAIL) {
        return -1;
    }
    if (pos == TERM_MAP_NOT_FOUND) {
        return 0;
    }
    SL(fo, d) = term_get_map_value(m, pos);
    return 1;
}

/* Map.get(m, k, default) */
static int ehls_map_get(struct ehls_run *r, size_t fo, int d, struct ehls_op mo, struct ehls_op ko, struct ehls_op dflt)
{
    term m = ehls_get(r, fo, mo);
    if (!term_is_map(m)) {
        return ehls_raise2(r, EHLS_RT(badmap), mo, fo);
    }
    int found = ehls_map_find(r, fo, d, m, ehls_get(r, fo, ko));
    if (found < 0) {
        return ehls_oom(r);
    }
    if (!found) {
        SL(fo, d) = ehls_get(r, fo, dflt);
    }
    return EHLS_OK;
}

/* ---- binaries of whole bytes */

enum { EHLS_SEG_INT = 1, EHLS_SEG_BIN = 2 };

struct ehls_seg
{
    int kind;
    int bits;          /* an integer's */
    int little;
    int size;          /* a binary's bytes, -1 all, -2 n * unit bits (building); an integer pattern: 1 signed */
    struct ehls_op x;  /* the value (building) or the slot it goes to (matching) */
    struct ehls_op n;  /* a size known when it runs */
    int unit;
};
#define EHLS_NOOP EHLS_IMM(term_from_int(0))

/* a segment's bits when its size comes from a term: -1 not whole bytes (badarg) */
static int64_t ehls_seg_bits(struct ehls_run *r, size_t fo, const struct ehls_seg *s)
{
    term n = ehls_get(r, fo, s->n);
    if (!term_is_integer(n) || term_to_int(n) < 0) {
        return -1;
    }
    int64_t bits = (int64_t) term_to_int(n) * s->unit;
    return bits % 8 == 0 ? bits : -1;
}

static int ehls_int64_of(term t, int64_t *out)
{
    if (term_is_integer(t)) {
        *out = term_to_int(t);
        return 1;
    }
    if (term_is_any_integer(t) && !term_is_bigint(t)) {
        *out = term_maybe_unbox_int64(t);
        return 1;
    }
    /* a bigint: badarg, as AtomVM's own binary construction */
    return 0;
}

static int ehls_bin_build(struct ehls_run *r, size_t fo, int d, struct ehls_seg *s, int n)
{
    Context *ctx = r->ctx;
    size_t total = 0;
    for (int i = 0; i < n; i++) {
        term x = ehls_get(r, fo, s[i].x);
        int64_t bits = s[i].size == -2 ? ehls_seg_bits(r, fo, &s[i]) : s[i].bits;
        if (bits < 0) {
            return ehls_raise(r, BADARG_ATOM);
        }
        if (s[i].kind == EHLS_SEG_INT) {
            int64_t v;
            if (!ehls_int64_of(x, &v)) {
                return ehls_raise(r, BADARG_ATOM);
            }
            total += bits / 8;
        } else {
            if (!term_is_binary(x)) {
                return ehls_raise(r, BADARG_ATOM);
            }
            size_t len = term_binary_size(x);
            if (s[i].size == -2) {
                if ((size_t) bits / 8 > len) {
                    return ehls_raise(r, BADARG_ATOM);
                }
                len = bits / 8;
            } else if (s[i].size >= 0) {
                if ((size_t) s[i].size > len) {
                    return ehls_raise(r, BADARG_ATOM);
                }
                len = s[i].size;
            }
            total += len;
        }
    }
    if (!ehls_ensure(r, term_binary_heap_size(total))) {
        return ehls_oom(r);
    }
    term b = term_create_uninitialized_binary(total, &ctx->heap, ctx->global);
    if (term_is_invalid_term(b)) {
        return ehls_oom(r);
    }
    uint8_t *p = (uint8_t *) term_binary_data(b);
    for (int i = 0; i < n; i++) {
        term x = ehls_get(r, fo, s[i].x);
        int64_t bits = s[i].size == -2 ? ehls_seg_bits(r, fo, &s[i]) : s[i].bits;
        if (s[i].kind == EHLS_SEG_INT) {
            int64_t v;
            ehls_int64_of(x, &v);
            int64_t bytes = bits / 8;
            for (int64_t j = 0; j < bytes; j++) {
                int64_t shift = s[i].little ? 8 * j : 8 * (bytes - 1 - j);
                /* past 64 bits: the sign's bytes */
                *p++ = shift >= 64 ? (v < 0 ? 0xFF : 0) : (uint8_t) ((uint64_t) v >> shift);
            }
        } else {
            size_t len = s[i].size == -2 ? (size_t) bits / 8 : s[i].size >= 0 ? (size_t) s[i].size : term_binary_size(x);
            memcpy(p, term_binary_data(x), len);
            p += len;
        }
    }
    SL(fo, d) = b;
    return EHLS_OK;
}

/* the segments of x into their slots: 1, no match: 0, -1 memory */
static int ehls_bin_match(struct ehls_run *r, size_t fo, term x, struct ehls_seg *s, int n)
{
    Context *ctx = r->ctx;
    size_t len = term_binary_size(x);
    size_t off = 0;
    size_t heap = 0;
    for (int i = 0; i < n; i++) {
        if (s[i].kind == EHLS_SEG_INT) {
            if (off + s[i].bits / 8 > len) {
                return 0;
            }
            off += s[i].bits / 8;
            heap += BOXED_INT64_SIZE;
        } else {
            size_t l = s[i].size >= 0 ? (size_t) s[i].size : len - off;
            if (off + l > len) {
                return 0;
            }
            heap += term_sub_binary_heap_size(x, l);
            off += l;
        }
    }
    if (off != len) {
        return 0;
    }
    /* x kept across the collection as a root of it */
    ctx->x[0] = x;
    if (memory_ensure_free_with_roots(ctx, heap, 1, ctx->x, MEMORY_NO_SHRINK) != MEMORY_GC_OK) {
        return -1;
    }
    x = ctx->x[0];
    const uint8_t *data = (const uint8_t *) term_binary_data(x);
    off = 0;
    for (int i = 0; i < n; i++) {
        if (s[i].kind == EHLS_SEG_INT) {
            int bytes = s[i].bits / 8;
            uint64_t v = 0;
            for (int j = 0; j < bytes; j++) {
                uint64_t b = data[off + j];
                v |= s[i].little ? b << (8 * j) : b << (8 * (bytes - 1 - j));
            }
            int64_t sv = (int64_t) v;
            if (s[i].size == 1 && bytes < 8 && (v >> (8 * bytes - 1)) & 1) {
                sv = (int64_t) (v | (~(uint64_t) 0 << (8 * bytes)));
            }
            if (s[i].x.slot >= 0) {
                SL(fo, s[i].x.slot) = term_make_maybe_boxed_int64(sv, &ctx->heap);
            }
            off += bytes;
        } else {
            size_t l = s[i].size >= 0 ? (size_t) s[i].size : len - off;
            if (s[i].x.slot >= 0) {
                SL(fo, s[i].x.slot) = term_maybe_create_sub_binary(x, off, l, &ctx->heap, ctx->global);
            }
            off += l;
        }
    }
    return 1;
}

/* ---- the NIFs */

/* ---- a server's state held by the runtime: direct calls (EHLS.NIF.Module) */

/*
 * A server placed as C that a placed caller calls with GenServer.call(Name, Request, :infinity) keeps its state here
 * (struct ehls_store), not in its process: the caller's C runs the server's handle_call/3 itself, in the caller's
 * process, on a copy of the state on the caller's heap; the state it gives back is copied into the store. One process
 * at a time holds the store, from the start of a callback (or a direct call) to its end, across its slices: another
 * finds it held, waits a millisecond in the BEAM and tries again. The server's process stays for its BEAM callers (its callbacks run on
 * the store too) and for its name; its own state is the atom ehls_store.
 */

#ifndef AVM_NO_SMP
/* the stores' lock, made at the first NIF call; first calls on two schedulers at once keep one (compare and swap) */
#ifndef AVM_NO_SMP
static _Atomic(Mutex *) ehls_store_mtx;
#define EHLS_STORE_LOCK() SMP_MUTEX_LOCK(atomic_load(&ehls_store_mtx))
#define EHLS_STORE_UNLOCK() SMP_MUTEX_UNLOCK(atomic_load(&ehls_store_mtx))
#else
#define EHLS_STORE_LOCK()
#define EHLS_STORE_UNLOCK()
#endif
#else
#define EHLS_STORE_LOCK()
#define EHLS_STORE_UNLOCK()
#endif

static inline term ehls_self(struct ehls_run *r)
{
    return term_from_local_process_id(r->ctx->process_id);
}

static int ehls_alive(GlobalContext *glb, term pid)
{
    Context *c = globalcontext_get_process_lock(glb, term_to_local_process_id(pid));
    if (c) {
        globalcontext_get_process_unlock(glb, c);
    }
    return c != NULL;
}

/* the server busy: a message (or a signal) waiting in its mailbox, or the process running or ready to run, so that it
   may have taken a message out of its mailbox and not yet its store. A direct call would pass that message (a cast
   before the call from the same process is handled first by gen_server), so the call goes by message. Read from outside
   the process: busy may be seen where it is not, which only costs the message. */
static int ehls_queued(GlobalContext *glb, term pid)
{
    Context *c = globalcontext_get_process_lock(glb, term_to_local_process_id(pid));
    if (!c) {
        return 1;
    }
    int q = c->mailbox.outer_first != NULL || c->mailbox.inner_first != NULL || context_get_flags(c, Running | Ready);
    globalcontext_get_process_unlock(glb, c);
    return q;
}

/* Held by another process: this one waits in the BEAM (the call-out EHLS.NIF.Module.held_wait/0, a millisecond), so that
   the holder runs, then tries again (where it stopped: its place's slice tag). EHLS_SUSPEND. */
static int ehls_held(struct ehls_run *r)
{
    ROOT(R_M) = EHLS_RT(nif_module);
    ROOT(R_F) = EHLS_RT(held_wait);
    ROOT(R_A) = term_nil();
    r->callout = 1;
    return EHLS_SUSPEND;
}

/* The holder gone (killed between two slices of its direct call): the server's handle_call/3 cut off halfway, its
   call-outs (a device's registers) done and its state the one before. The server ends as a crash ends it (reason
   ehls_caller_down; no terminate/2), so that its state and its device do not drift apart. Under the store's lock. */
static void ehls_holder_gone(GlobalContext *glb, struct ehls_store *s)
{
    if (!s->holder || ehls_alive(glb, s->holder)) {
        return;
    }
    if (s->holder != s->owner && s->owner && !s->stopping) {
        s->stopping = 1;
        Context *c = globalcontext_get_process_lock(glb, term_to_local_process_id(s->owner));
        if (c) {
            mailbox_send_term_signal(c, KillSignal, EHLS_RT(caller_down));
            globalcontext_get_process_unlock(glb, c);
        }
    }
    s->holder = 0;
}

/* the store taken by this process: EHLS_OK, EHLS_SUSPEND (held by another, again at the next slice), -2 (held by this
   one already). A holder that is gone ends the server (ehls_holder_gone) and leaves the store free. */
static int ehls_store_take(struct ehls_run *r, struct ehls_store *s)
{
    term self = ehls_self(r);
    int rc = EHLS_OK;
    EHLS_STORE_LOCK();
    ehls_holder_gone(r->ctx->global, s);
    if (s->holder == self) {
        rc = -2;
    } else if (s->holder && ehls_alive(r->ctx->global, s->holder)) {
        rc = EHLS_SUSPEND;
    } else {
        s->holder = self;
    }
    EHLS_STORE_UNLOCK();
    return rc;
}

static void ehls_store_release(struct ehls_store *s)
{
    EHLS_STORE_LOCK();
    s->holder = 0;
    EHLS_STORE_UNLOCK();
}

/* every store this process holds released: before a raise of the NIF itself (out of memory for its continuation, a
   bad continuation), which leaves the C without its own ends (a held store would wait for good on a live holder) */
static void ehls_release_mine(Context *ctx)
{
    term self = term_from_local_process_id(ctx->process_id);
    EHLS_STORE_LOCK();
    for (int i = 0; i < ehls_nif_module_store_count; i++) {
        if (ehls_nif_module_stores[i].holder == self) {
            ehls_nif_module_stores[i].holder = 0;
        }
    }
    EHLS_STORE_UNLOCK();
}

/* the held state copied onto this process's heap, into SL(fo, d) */
static int ehls_store_load(struct ehls_run *r, struct ehls_store *s, size_t fo, int d)
{
    if (!ehls_ensure(r, memory_estimate_usage(s->state))) {
        return ehls_oom(r);
    }
    SL(fo, d) = memory_copy_term_tree(&r->ctx->heap, s->state);
    return EHLS_OK;
}

/* st kept as the held state, copied into a heap of the store's own; nothing to do when it is the state loaded */
static int ehls_store_save(struct ehls_run *r, struct ehls_store *s, term st, term loaded)
{
    if (s->has && st == loaded) {
        return EHLS_OK;
    }
    Heap h;
    if (memory_init_heap(&h, memory_estimate_usage(st) + 1) != MEMORY_GC_OK) {
        return ehls_oom(r);
    }
    term c = memory_copy_term_tree(&h, st);
    if (s->has) {
        memory_destroy_heap(&s->heap, r->ctx->global);
    }
    s->heap = h;
    s->state = c;
    s->has = 1;
    return EHLS_OK;
}

/* the server ended by its holder: the store released and stopping until its process runs init again in a new one (its
   state kept for its terminate/2): meanwhile direct calls go by message and its own callbacks are skipped (the messages
   it takes before its end: no reply, as from a server that is stopping) */
static term ehls_store_end(struct ehls_store *s)
{
    EHLS_STORE_LOCK();
    term pid = s->owner;
    s->stopping = 1;
    s->holder = 0;
    EHLS_STORE_UNLOCK();
    return pid;
}

/* the server's process ended with reason, from here (before the caller goes on, so that its end does not depend on the
   caller living): a stop as gen_server's ({'$stop', Reason}: its terminate/2, then exit(Reason)), or a crash as an
   exception in its callback ends it (the reason the process's own, no terminate/2) */
static int ehls_end_process(struct ehls_run *r, term pid, term reason, int crash)
{
    GlobalContext *glb = r->ctx->global;
    if (!pid) {
        return EHLS_OK;
    }
    if (crash) {
        Context *c = globalcontext_get_process_lock(glb, term_to_local_process_id(pid));
        if (c) {
            mailbox_send_term_signal(c, KillSignal, reason);
            globalcontext_get_process_unlock(glb, c);
        }
        return EHLS_OK;
    }
    ROOT(R_OUTCOME) = reason;
    if (!ehls_ensure(r, TUPLE_SIZE(2))) {
        return ehls_oom(r);
    }
    term m = term_alloc_tuple(2, &r->ctx->heap);
    term_put_tuple_element(m, 0, EHLS_RT(dstop));
    term_put_tuple_element(m, 1, ROOT(R_OUTCOME));
    globalcontext_send_message(glb, term_to_local_process_id(pid), m);
    return EHLS_OK;
}

/* exit {Reason, {'Elixir.GenServer', call, [Name, Request, infinity]}}, as GenServer.call/3 exits (Request in SL(fo, lreq)) */
static int ehls_call_exit(struct ehls_run *r, term reason, term name, size_t fo, int lreq)
{
    ROOT(R_REASON) = reason;
    if (!ehls_ensure(r, TUPLE_SIZE(2) + TUPLE_SIZE(3) + 3 * CONS_SIZE)) {
        return ehls_oom(r);
    }
    Heap *h = &r->ctx->heap;
    term l = term_list_prepend(EHLS_RT(infinity), term_nil(), h);
    l = term_list_prepend(SL(fo, lreq), l, h);
    l = term_list_prepend(name, l, h);
    term c = term_alloc_tuple(3, h);
    term_put_tuple_element(c, 0, EHLS_RT(genserver));
    term_put_tuple_element(c, 1, EHLS_RT(call));
    term_put_tuple_element(c, 2, l);
    term t = term_alloc_tuple(2, h);
    term_put_tuple_element(t, 0, ROOT(R_REASON));
    term_put_tuple_element(t, 1, c);
    return ehls_raise_class(r, LOWERCASE_EXIT_ATOM, t);
}

/*
 * The server ended in a direct call, as gen_server ends it: its process ended here (ehls_end_process: a stop, or crash
 * as an exception ends it), then the call-out EHLS.NIF.Module.direct_end(Pid, Outcome) waits for it to be down and gives
 * Outcome: {reply, Reply} (replies: Reply in ROOT(R_RET)), else {exit, Exit}, the caller's exit as GenServer.call/3
 * gives it ({Reason, {GenServer, call, [...]}}). EHLS_CALLOUT.
 */
static int ehls_direct_stop(struct ehls_run *r, struct ehls_store *s, term reason, int replies, int crash, term name, size_t fo, int lreq)
{
    /* the reason kept in the root frame (R_CLASS is free until an exception); the stop message's room first, so that
       the store is not left stopping without its process told */
    ROOT(R_CLASS) = reason;
    if (!ehls_ensure(r, TUPLE_SIZE(2))) {
        ehls_store_release(s);
        return ehls_oom(r);
    }
    term pid = ehls_store_end(s);
    int rc = ehls_end_process(r, pid, ROOT(R_CLASS), crash);
    if (rc != EHLS_OK) {
        return rc;
    }
    term tag = EHLS_RT(reply);
    if (!replies) {
        rc = ehls_call_exit(r, ROOT(R_CLASS), name, fo, lreq);
        if (rc != EHLS_EXC || !pid) {
            return rc;
        }
        ROOT(R_RET) = ROOT(R_REASON);
        tag = LOWERCASE_EXIT_ATOM;
    }
    if (!ehls_ensure(r, TUPLE_SIZE(2) + 2 * CONS_SIZE)) {
        return ehls_oom(r);
    }
    Heap *h = &r->ctx->heap;
    term outcome = term_alloc_tuple(2, h);
    term_put_tuple_element(outcome, 0, tag);
    term_put_tuple_element(outcome, 1, ROOT(R_RET));
    term l = term_list_prepend(outcome, term_nil(), h);
    ROOT(R_A) = term_list_prepend(pid, l, h);
    ROOT(R_M) = EHLS_RT(nif_module);
    ROOT(R_F) = EHLS_RT(direct_end);
    r->callout = 1;
    return EHLS_CALLOUT;
}

/*
 * A direct call of the server registered as name, its state held in s: EHLS_OK (the store taken, the state copied into
 * SL(fo, ls)), EHLS_SUSPEND (held by another process: a wait, then again: ehls_held), EHLS_EXC, or -1: not held here (no
 * process of that name, or not the one whose state s holds, or messages waiting for it): GenServer.call by message.
 */
static int ehls_direct_begin(struct ehls_run *r, struct ehls_store *s, term name, size_t fo, int ls, int lreq)
{
    GlobalContext *glb = r->ctx->global;
    term pid = globalcontext_get_registered_process(glb, term_to_atom_index(name));
    term self = ehls_self(r);
    int rc = EHLS_OK;
    EHLS_STORE_LOCK();
    ehls_holder_gone(glb, s);
    if (!term_is_local_pid(pid) || !s->has || s->stopping || s->waiting || s->owner != pid || ehls_queued(glb, pid)) {
        rc = -1;
    } else if (pid == self || s->holder == self) {
        rc = -2;
    } else if (s->holder && ehls_alive(glb, s->holder)) {
        rc = EHLS_SUSPEND;
    } else {
        s->holder = self;
    }
    EHLS_STORE_UNLOCK();
    if (rc == -2) {
        /* the server's call of itself (gen_server's calling_self) */
        return ehls_call_exit(r, EHLS_RT(calling_self), name, fo, lreq);
    }
    if (rc == EHLS_SUSPEND) {
        return ehls_held(r);
    }
    if (rc != EHLS_OK) {
        return rc;
    }
    rc = ehls_store_load(r, s, fo, ls);
    if (rc != EHLS_OK) {
        ehls_store_release(s);
    }
    return rc;
}

/* the From of a direct call: {self(), a new reference}, into SL(fo, d) */
static int ehls_direct_from(struct ehls_run *r, size_t fo, int d)
{
    Context *ctx = r->ctx;
    if (!ehls_ensure(r, TUPLE_SIZE(2) + TERM_BOXED_REFERENCE_SHORT_SIZE)) {
        return ehls_oom(r);
    }
    term ref = term_from_ref_ticks(globalcontext_get_ref_ticks(ctx->global), &ctx->heap);
    term t = term_alloc_tuple(2, &ctx->heap);
    term_put_tuple_element(t, 0, ehls_self(r));
    term_put_tuple_element(t, 1, ref);
    SL(fo, d) = t;
    return EHLS_OK;
}

/*
 * handle_call/3 gave v in a direct call, taken as AtomVM's gen_server takes it: {reply, Reply, State} keeps State
 * (unless it is the state loaded, SL(fo, ls)) and gives Reply (*out), and so does {reply, Reply, State, Timeout} (its
 * timeout or {continue, C} not acted on: they need the server's loop); {stop, Reason, Reply, State} gives Reply and
 * stops the server with Reason; {stop, Reason, State} stops it and the caller exits; any other value stops it with
 * {error, unexpected_reply}. The store released.
 */
static int ehls_direct_end(struct ehls_run *r, struct ehls_store *s, term name, size_t fo, int lreq, int ls, term v, term *out)
{
    int a = term_is_tuple(v) ? term_get_tuple_arity(v) : 0;
    term tag = a ? term_get_tuple_element(v, 0) : term_nil();
    if ((a == 3 || a == 4) && tag == EHLS_RT(reply)) {
        int rc = ehls_store_save(r, s, term_get_tuple_element(v, 2), SL(fo, ls));
        ehls_store_release(s);
        if (rc == EHLS_OK) {
            *out = term_get_tuple_element(v, 1);
        }
        return rc;
    }
    if ((a == 3 || a == 4) && tag == EHLS_RT(stop)) {
        /* the state kept for its terminate/2 */
        ROOT(R_RET) = v;
        int rc = ehls_store_save(r, s, term_get_tuple_element(v, a - 1), SL(fo, ls));
        if (rc != EHLS_OK) {
            ehls_store_release(s);
            return rc;
        }
        v = ROOT(R_RET);
        ROOT(R_RET) = a == 4 ? term_get_tuple_element(v, 2) : term_nil();
        return ehls_direct_stop(r, s, term_get_tuple_element(v, 1), a == 4, 0, name, fo, lreq);
    }
    if (!ehls_ensure(r, TUPLE_SIZE(2))) {
        ehls_store_release(s);
        return ehls_oom(r);
    }
    term reason = term_alloc_tuple(2, &r->ctx->heap);
    term_put_tuple_element(reason, 0, ERROR_ATOM);
    term_put_tuple_element(reason, 1, EHLS_RT(unexpected_reply));
    /* gen_server's system_terminate: a stop (terminate/2 on the state before the call) */
    return ehls_direct_stop(r, s, reason, 0, 0, name, fo, lreq);
}

/* handle_call/3 raised in a direct call (the exception in the root frame): the server ends with the reason its process
   would exit with ({Reason, Stack} for an error, {{nocatch, Value}, Stack} for a throw, the stack empty here; an exit's
   reason) and the caller exits */
static int ehls_direct_fail(struct ehls_run *r, struct ehls_store *s, term name, size_t fo, int lreq)
{
    term class = ROOT(R_CLASS);
    if (class == LOWERCASE_EXIT_ATOM) {
        return ehls_direct_stop(r, s, ROOT(R_REASON), 0, 1, name, fo, lreq);
    }
    if (!ehls_ensure(r, 2 * TUPLE_SIZE(2))) {
        ehls_store_release(s);
        return ehls_oom(r);
    }
    term e = ROOT(R_REASON);
    if (class == THROW_ATOM) {
        term t = term_alloc_tuple(2, &r->ctx->heap);
        term_put_tuple_element(t, 0, EHLS_RT(nocatch));
        term_put_tuple_element(t, 1, e);
        e = t;
    }
    term reason = term_alloc_tuple(2, &r->ctx->heap);
    term_put_tuple_element(reason, 0, e);
    term_put_tuple_element(reason, 1, term_nil());
    return ehls_direct_stop(r, s, reason, 0, 1, name, fo, lreq);
}

/*
 * A callback of a held server run in its own process (init, a BEAM caller's request): kind 0 init/1, 1 handle_call/3,
 * 2 handle_cast/2, handle_info/2 and handle_continue/2, 3 terminate/2, its n arguments in SL(fo, 1..n). Begin: the store taken (EHLS_SUSPEND: held,
 * a wait, then again: ehls_held); a state argument that is ehls_store (as init left it) replaced by the held state (SL(fo,
 * n + 1) the same, for the end). Any other state: the callback as it is, nothing held (SL(fo, n + 2) = 0).
 */
static int ehls_cb_begin(struct ehls_run *r, struct ehls_store *s, term name, int kind, size_t fo, int n)
{
    term self = ehls_self(r);
    if (kind == 0) {
        /* only the process registered as the module's name holds its state (gen_server registers it before init):
           another instance keeps its own */
        term pid = globalcontext_get_registered_process(r->ctx->global, term_to_atom_index(name));
        if (pid != self) {
            SL(fo, n + 2) = term_from_int(0);
            return EHLS_OK;
        }
    } else if (SL(fo, n) != EHLS_RT(held)) {
        SL(fo, n + 2) = term_from_int(0);
        return EHLS_OK;
    } else {
        EHLS_STORE_LOCK();
        int stopping = s->stopping || !s->has;
        term owner = s->owner;
        EHLS_STORE_UNLOCK();
        if (owner != self) {
            /* the state is another process's (this one's ended without its stop) */
            return ehls_raise(r, EHLS_RT(badarg));
        }
        if (stopping && kind != 3) {
            return EHLS_SKIP;
        }
    }
    int rc = ehls_store_take(r, s);
    if (rc == -2) {
        return ehls_raise(r, EHLS_RT(badarg));
    }
    if (rc == EHLS_SUSPEND) {
        /* held by a direct call: direct calls meanwhile go by message (this callback's message first, as gen_server) */
        EHLS_STORE_LOCK();
        s->waiting = kind > 0;
        EHLS_STORE_UNLOCK();
        return ehls_held(r);
    }
    if (rc != EHLS_OK) {
        return rc;
    }
    EHLS_STORE_LOCK();
    s->waiting = 0;
    EHLS_STORE_UNLOCK();
    SL(fo, n + 2) = term_from_int(1);
    if (kind == 0) {
        return EHLS_OK;
    }
    if (!s->has || (s->stopping && kind != 3)) {
        /* the server ended by a direct call meanwhile: its process is being stopped */
        ehls_store_release(s);
        return EHLS_SKIP;
    }
    rc = ehls_store_load(r, s, fo, n);
    if (rc != EHLS_OK) {
        ehls_store_release(s);
        return rc;
    }
    SL(fo, n + 1) = SL(fo, n);
    return EHLS_OK;
}

/* a skipped callback of a server being stopped: {noreply, ehls_store} (no reply to a call: its caller exits with the
   server's reason once it is down) */
static int ehls_cb_skip(struct ehls_run *r, term *ret)
{
    if (!ehls_ensure(r, TUPLE_SIZE(2))) {
        return ehls_oom(r);
    }
    term t = term_alloc_tuple(2, &r->ctx->heap);
    term_put_tuple_element(t, 0, EHLS_RT(noreply));
    term_put_tuple_element(t, 1, EHLS_RT(held));
    *ret = t;
    return EHLS_OK;
}

static void ehls_cb_abort(struct ehls_run *r, struct ehls_store *s, size_t fo, int n)
{
    if (term_to_int(SL(fo, n + 2))) {
        ehls_store_release(s);
    }
}

/* the callback gave v: the state in it ({ok, S...} of init, {reply, _, S...}, {noreply, S...}, {stop, ..., S}) kept,
   and ehls_store in its place (*ret); init's makes this process the owner. The store released. */
static int ehls_cb_end(struct ehls_run *r, struct ehls_store *s, int kind, size_t fo, int n, term v, term *ret)
{
    if (!term_to_int(SL(fo, n + 2))) {
        *ret = v;
        return EHLS_OK;
    }
    if (kind == 3) {
        /* terminate/2: the process ends, its state dropped */
        EHLS_STORE_LOCK();
        int had = s->has;
        s->has = 0;
        s->stopping = 1;
        s->holder = 0;
        EHLS_STORE_UNLOCK();
        if (had) {
            memory_destroy_heap(&s->heap, r->ctx->global);
        }
        *ret = v;
        return EHLS_OK;
    }
    int a = term_is_tuple(v) ? term_get_tuple_arity(v) : 0;
    term tag = a ? term_get_tuple_element(v, 0) : term_nil();
    int pos = -1;
    if (kind == 0 && a >= 2 && tag == EHLS_RT(ok)) {
        pos = 1;
    } else if (kind == 1 && (a == 3 || a == 4) && tag == EHLS_RT(reply)) {
        pos = 2;
    } else if (kind > 0 && (a == 2 || a == 3) && tag == EHLS_RT(noreply)) {
        pos = 1;
    } else if (kind > 0 && (a == 3 || (kind == 1 && a == 4)) && tag == EHLS_RT(stop)) {
        pos = a - 1;
    }
    if (pos < 0) {
        ehls_store_release(s);
        *ret = v;
        return EHLS_OK;
    }
    int rc = ehls_store_save(r, s, term_get_tuple_element(v, pos), kind ? SL(fo, n + 1) : term_invalid_term());
    if (rc != EHLS_OK) {
        ehls_store_release(s);
        return rc;
    }
    if (kind == 0) {
        EHLS_STORE_LOCK();
        s->owner = ehls_self(r);
        s->stopping = 0;
        s->waiting = 0;
        EHLS_STORE_UNLOCK();
    } else if (tag == EHLS_RT(stop)) {
        /* the server stopping by its own callback: no direct call meanwhile; its state kept for its terminate/2 */
        EHLS_STORE_LOCK();
        s->stopping = 1;
        EHLS_STORE_UNLOCK();
    }
    ROOT(R_RET) = v;
    if (!ehls_ensure(r, TUPLE_SIZE(a))) {
        ehls_store_release(s);
        return ehls_oom(r);
    }
    v = ROOT(R_RET);
    term t = term_alloc_tuple(a, &r->ctx->heap);
    for (int i = 0; i < a; i++) {
        term_put_tuple_element(t, i, i == pos ? EHLS_RT(held) : term_get_tuple_element(v, i));
    }
    ehls_store_release(s);
    *ret = t;
    return EHLS_OK;
}

static void ehls_nif_module_init(GlobalContext *glb)
{
#ifndef AVM_NO_SMP
    if (!atomic_load(&ehls_store_mtx)) {
        Mutex *m = smp_mutex_create();
        Mutex *none = NULL;
        if (!atomic_compare_exchange_strong(&ehls_store_mtx, &none, m)) {
            smp_mutex_destroy(m);
        }
    }
#endif
    if (ehls_rt.ready) {
        return;
    }
    for (int i = 0; i < ehls_nif_module_atom_count; i++) {
        ehls_nif_module_atoms[i] = globalcontext_make_atom(glb, ehls_nif_module_atom_names[i]);
    }
    ehls_rt.done = globalcontext_make_atom(glb, ATOM_STR("\x4", "done"));
    ehls_rt.more = globalcontext_make_atom(glb, ATOM_STR("\x4", "more"));
    ehls_rt.call = globalcontext_make_atom(glb, ATOM_STR("\x4", "call"));
    ehls_rt.raise = globalcontext_make_atom(glb, ATOM_STR("\x5", "raise"));
    ehls_rt.badmap = globalcontext_make_atom(glb, ATOM_STR("\x6", "badmap"));
    ehls_rt.badkey = globalcontext_make_atom(glb, ATOM_STR("\x6", "badkey"));
    ehls_rt.function_clause = globalcontext_make_atom(glb, ATOM_STR("\xF", "function_clause"));
    ehls_rt.badarg = BADARG_ATOM;
    ehls_rt.genserver = globalcontext_make_atom(glb, ATOM_STR("\x10", "Elixir.GenServer"));
    ehls_rt.infinity = globalcontext_make_atom(glb, ATOM_STR("\x8", "infinity"));
    ehls_rt.calling_self = globalcontext_make_atom(glb, ATOM_STR("\xC", "calling_self"));
    ehls_rt.nocatch = globalcontext_make_atom(glb, ATOM_STR("\x7", "nocatch"));
    ehls_rt.reply = globalcontext_make_atom(glb, ATOM_STR("\x5", "reply"));
    ehls_rt.noreply = globalcontext_make_atom(glb, ATOM_STR("\x7", "noreply"));
    ehls_rt.stop = globalcontext_make_atom(glb, ATOM_STR("\x4", "stop"));
    ehls_rt.ok = OK_ATOM;
    ehls_rt.held = globalcontext_make_atom(glb, ATOM_STR("\xA", "ehls_store"));
    ehls_rt.nif_module = globalcontext_make_atom(glb, ATOM_STR("\x16", "Elixir.EHLS.NIF.Module"));
    ehls_rt.direct_end = globalcontext_make_atom(glb, ATOM_STR("\xA", "direct_end"));
    ehls_rt.unexpected_reply = globalcontext_make_atom(glb, ATOM_STR("\x10", "unexpected_reply"));
    ehls_rt.held_wait = globalcontext_make_atom(glb, ATOM_STR("\x9", "held_wait"));
    ehls_rt.dstop = globalcontext_make_atom(glb, ATOM_STR("\x5", "$stop"));
    ehls_rt.caller_down = globalcontext_make_atom(glb, ATOM_STR("\x10", "ehls_caller_down"));
    ehls_rt.ready = 1;
}

/* a run of the C from an entry: its slice the entry module's, else the build's (kept across its suspensions: a resume
   names its entry) */
static void ehls_run_start(struct ehls_run *r, Context *ctx, const struct ehls_nif_module_entry *en)
{
    r->ctx = ctx;
    r->callout = 0;
    r->raised = 0;
    const struct ehls_loop_io *io = ehls_loop_platform_io ? ehls_loop_platform_io() : NULL;
    r->slicing = io && io->cycles && io->cycles_per_us;
    if (r->slicing) {
        r->t0 = io->cycles();
        r->slice = (en->slice_us ? en->slice_us : ehls_nif_module_slice_us) * io->cycles_per_us;
    }
}

/* an entry's frames, with EHLS_HEADROOM more if it can have them; the live terms are read back from argv (rooted) */
static int ehls_entry_ensure(Context *ctx, size_t frames, size_t nroots, term *argv)
{
    if (memory_ensure_free_with_roots(ctx, frames + EHLS_HEADROOM, nroots, argv, MEMORY_NO_SHRINK) == MEMORY_GC_OK) {
        return 1;
    }
    return memory_ensure_free_with_roots(ctx, frames, nroots, argv, MEMORY_NO_SHRINK) == MEMORY_GC_OK;
}

/* the outcome of the entry, as the NIF's value; the frames popped to depth0 */
static term ehls_finish(struct ehls_run *r, int rc, term v, int entry, size_t depth0)
{
    Context *ctx = r->ctx;
    term result;
    if (rc == EHLS_OK) {
        ROOT(R_RET) = v;
        if (!ehls_ensure(r, TUPLE_SIZE(2))) {
            goto oom;
        }
        result = term_alloc_tuple(2, &ctx->heap);
        term_put_tuple_element(result, 0, EHLS_RT(done));
        term_put_tuple_element(result, 1, ROOT(R_RET));
    } else if (rc == EHLS_EXC) {
        if (!ehls_ensure(r, TUPLE_SIZE(3))) {
            goto oom;
        }
        result = term_alloc_tuple(3, &ctx->heap);
        term_put_tuple_element(result, 0, EHLS_RT(raise));
        term_put_tuple_element(result, 1, ROOT(R_CLASS));
        term_put_tuple_element(result, 2, ROOT(R_REASON));
    } else {
        /* the frames below the root, into {Entry, {Slots...}} */
        size_t n = ehls_depth(ctx) - r->root;
        size_t need = TUPLE_SIZE(n) + TUPLE_SIZE(2) + TUPLE_SIZE(5);
        if (!ehls_ensure(r, need)) {
            goto oom;
        }
        term slots = term_alloc_tuple(n, &ctx->heap);
        for (size_t i = 0; i < n; i++) {
            term_put_tuple_element(slots, i, ctx->e[i]);
        }
        term cont = term_alloc_tuple(2, &ctx->heap);
        term_put_tuple_element(cont, 0, term_from_int(entry));
        term_put_tuple_element(cont, 1, slots);
        if (r->callout) {
            result = term_alloc_tuple(5, &ctx->heap);
            term_put_tuple_element(result, 0, EHLS_RT(call));
            term_put_tuple_element(result, 1, ROOT(R_M));
            term_put_tuple_element(result, 2, ROOT(R_F));
            term_put_tuple_element(result, 3, ROOT(R_A));
            term_put_tuple_element(result, 4, cont);
        } else {
            result = term_alloc_tuple(2, &ctx->heap);
            term_put_tuple_element(result, 0, EHLS_RT(more));
            term_put_tuple_element(result, 1, cont);
        }
    }
    ctx->e = context_stack_base(ctx) - depth0;
    return result;
oom:
    ctx->e = context_stack_base(ctx) - depth0;
    ehls_release_mine(ctx);
    RAISE_ERROR(OUT_OF_MEMORY_ATOM);
}

static term nif_server(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    ehls_nif_module_init(ctx->global);
    int e = -1;
    int arity = 0;
    if (term_is_list(argv[2])) {
        for (term l = argv[2]; term_is_nonempty_list(l); l = term_get_list_tail(l)) {
            arity++;
        }
    }
    for (int i = 0; i < ehls_nif_module_entry_count; i++) {
        const struct ehls_nif_module_entry *en = &ehls_nif_module_entries[i];
        if (argv[0] == ehls_nif_module_atoms[en->mod] && argv[1] == ehls_nif_module_atoms[en->fun] && arity == en->arity) {
            e = i;
            break;
        }
    }
    if (e < 0 || !term_is_list(argv[2])) {
        RAISE_ERROR(BADARG_ATOM);
    }
    const struct ehls_nif_module_entry *en = &ehls_nif_module_entries[e];

    struct ehls_run run;
    struct ehls_run *r = &run;
    ehls_run_start(r, ctx, en);
    size_t depth0 = ehls_depth(ctx);
    /* the root frame, the arguments kept in it while the entry's frame is pushed */
    if (!ehls_entry_ensure(ctx, R_SIZE + en->frame, 3, argv)) {
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    term args = argv[2];
    ctx->e -= R_SIZE;
    for (int i = 0; i < R_SIZE; i++) {
        ctx->e[i] = term_nil();
    }
    r->root = ehls_depth(ctx);
    ROOT(R_A) = args;
    ctx->e -= en->frame;
    for (int i = 0; i < en->frame; i++) {
        ctx->e[i] = term_nil();
    }
    size_t fo = ehls_depth(ctx);
    SL(fo, 0) = term_from_int(0);
    int k = 1;
    for (term l = ROOT(R_A); term_is_nonempty_list(l); l = term_get_list_tail(l)) {
        SL(fo, k++) = term_get_list_head(l);
    }
    ROOT(R_A) = term_nil();
    term v = term_nil();
    int rc = en->fn(r, fo, 0, &v);
    return ehls_finish(r, rc, v, e, depth0);
}

static term ehls_resume(Context *ctx, term argv[], int nroots, int raised);

static term nif_server_resume(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    return ehls_resume(ctx, argv, 2, 0);
}

/* the call-out raised Class:Reason: the C goes on from where it stopped with that exception */
static term nif_server_raise(Context *ctx, int argc, term argv[])
{
    UNUSED(argc);
    return ehls_resume(ctx, argv, 3, 1);
}

static term ehls_resume(Context *ctx, term argv[], int nroots, int raised)
{
    ehls_nif_module_init(ctx->global);
    term cont = argv[0];
    if (!term_is_tuple(cont) || term_get_tuple_arity(cont) != 2 || !term_is_integer(term_get_tuple_element(cont, 0))
        || !term_is_tuple(term_get_tuple_element(cont, 1))) {
        ehls_release_mine(ctx);
        RAISE_ERROR(BADARG_ATOM);
    }
    int e = term_to_int(term_get_tuple_element(cont, 0));
    if (e < 0 || e >= ehls_nif_module_entry_count) {
        ehls_release_mine(ctx);
        RAISE_ERROR(BADARG_ATOM);
    }
    const struct ehls_nif_module_entry *en = &ehls_nif_module_entries[e];
    size_t n = term_get_tuple_arity(term_get_tuple_element(cont, 1));

    struct ehls_run run;
    struct ehls_run *r = &run;
    ehls_run_start(r, ctx, en);
    size_t depth0 = ehls_depth(ctx);
    if (!ehls_entry_ensure(ctx, R_SIZE + n, nroots, argv)) {
        ehls_release_mine(ctx);
        RAISE_ERROR(OUT_OF_MEMORY_ATOM);
    }
    term slots = term_get_tuple_element(argv[0], 1);
    term outcome = raised ? term_nil() : argv[1];
    ctx->e -= R_SIZE;
    for (int i = 0; i < R_SIZE; i++) {
        ctx->e[i] = term_nil();
    }
    r->root = ehls_depth(ctx);
    ROOT(R_OUTCOME) = outcome;
    if (raised) {
        ROOT(R_CLASS) = argv[1];
        ROOT(R_REASON) = argv[2];
        r->raised = 1;
    }
    ctx->e -= n;
    for (size_t i = 0; i < n; i++) {
        ctx->e[i] = term_get_tuple_element(slots, i);
    }
    size_t fo = r->root + en->frame;
    term v = term_nil();
    int rc = en->fn(r, fo, 1, &v);
    return ehls_finish(r, rc, v, e, depth0);
}

static const struct Nif server_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_server };
static const struct Nif server_resume_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_server_resume };
static const struct Nif server_raise_nif = { .base.type = NIFFunctionType, .nif_ptr = nif_server_raise };

#endif
