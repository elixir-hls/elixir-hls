/* host test only: what the Zephyr port's sys.c does for NIF collections (generic_unix has no such list) */
#include <string.h>
#include <nifs.h>
#include <platform_nifs.h>
#include <portnifloader.h>
struct NifCollectionDefListItem *nif_collection_list;
const struct Nif *__real_platform_nifs_get_nif(const char *nifname);
static const struct Nif *ehls_test_get_nif(const char *nifname);
const struct Nif *__wrap_platform_nifs_get_nif(const char *nifname)
{
    const struct Nif *res = __real_platform_nifs_get_nif(nifname);
    if (res) return res;
    res = ehls_test_get_nif(nifname);
    if (res) return res;
    for (struct NifCollectionDefListItem *item = nif_collection_list; item != NULL; item = item->next) {
        res = item->def->nif_collection_resolve_nif_cb(nifname);
        if (res) return res;
    }
    return NULL;
}

/* host test only: the registers and time of a loop instance's C (ehls_nif.c, hwnif:loop/5), a model: register 0
   stat, 1 arg, 2 cmd. A write of cmd is answered in stat (bit 8 done, its low byte) after as many reads of stat as
   arg's value / 2 when arg is even (0 at once), never when cmd has bit 7 set; stat reads 0 until then. The time
   (ms) goes on by one at each read, the cycles by 100 at each look (1 a microsecond). */
#include <stdint.h>
#include "ehls_nif.h"
static uint32_t m_stat, m_arg, m_wait, m_ms, m_cyc;
static int m_pending;
static uint32_t m_read(uint32_t r)
{
    if (r != 0) return 0;
    if (m_pending && m_wait == 0) {
        m_pending = 0;
        return m_stat;
    }
    if (m_pending) m_wait--;
    return m_pending ? 0 : m_stat;
}
static void m_write(uint32_t r, uint32_t v)
{
    if (r == 1) m_arg = v;
    if (r == 2) {
        m_stat = 0;
        m_pending = (v & 0x80) == 0;
        m_wait = (m_arg & 1) ? 0 : m_arg / 2;
        if (m_pending) m_stat = 0x100 | (v & 0xFF);
    }
}
static uint32_t m_now_ms(void) { return m_ms++; }
static uint32_t m_cycles(void) { return m_cyc += 100; }
static const struct ehls_loop_io m_io = { m_read, m_write, m_now_ms, m_cycles, 1, 3 };
const struct ehls_loop_io *ehls_loop_platform_io(void) { return &m_io; }

/* host test only: the runtime's test hooks (ehls_nif.c, EHLS_HOST_TEST) as NIFs
     ehls_test:mode(N)           ehls_test_mode (bit 0: binary_part/3 collects)
     ehls_test:fail_alloc(K)     the next loop set allocation fails at its K-th buffer
     ehls_test:take_slot(Li)     loop Li's kept set taken out (held here; the slot empty)
     ehls_test:put_slot(Li)      the set held put back (kept if the slot is empty, else freed)
     ehls_test:slot_kept(Li)     whether loop Li's slot holds a set */
#include <context.h>
#include <defaultatoms.h>
#include <term.h>
struct loop_work;
extern int ehls_test_mode, ehls_test_fail_alloc;
struct loop_work *ehls_test_slot_take(int li);
void ehls_test_slot_put(int li, struct loop_work *w);
int ehls_test_slot_kept(int li);
static struct loop_work *t_held;
static term t_mode(Context *ctx, int argc, term argv[]) { (void) ctx; (void) argc; ehls_test_mode = term_to_int(argv[0]); return OK_ATOM; }
static term t_fail(Context *ctx, int argc, term argv[]) { (void) ctx; (void) argc; ehls_test_fail_alloc = term_to_int(argv[0]); return OK_ATOM; }
static term t_take(Context *ctx, int argc, term argv[])
{
    (void) ctx; (void) argc;
    t_held = ehls_test_slot_take(term_to_int(argv[0]));
    return t_held ? OK_ATOM : FALSE_ATOM;
}
static term t_put(Context *ctx, int argc, term argv[])
{
    (void) ctx; (void) argc;
    if (t_held) ehls_test_slot_put(term_to_int(argv[0]), t_held);
    t_held = NULL;
    return OK_ATOM;
}
static term t_kept(Context *ctx, int argc, term argv[]) { (void) ctx; (void) argc; return ehls_test_slot_kept(term_to_int(argv[0])) ? TRUE_ATOM : FALSE_ATOM; }
static const struct Nif t_mode_nif = { .base.type = NIFFunctionType, .nif_ptr = t_mode };
static const struct Nif t_fail_nif = { .base.type = NIFFunctionType, .nif_ptr = t_fail };
static const struct Nif t_take_nif = { .base.type = NIFFunctionType, .nif_ptr = t_take };
static const struct Nif t_put_nif = { .base.type = NIFFunctionType, .nif_ptr = t_put };
static const struct Nif t_kept_nif = { .base.type = NIFFunctionType, .nif_ptr = t_kept };
static const struct Nif *ehls_test_get_nif(const char *n)
{
    if (strcmp(n, "ehls_test:mode/1") == 0) return &t_mode_nif;
    if (strcmp(n, "ehls_test:fail_alloc/1") == 0) return &t_fail_nif;
    if (strcmp(n, "ehls_test:take_slot/1") == 0) return &t_take_nif;
    if (strcmp(n, "ehls_test:put_slot/1") == 0) return &t_put_nif;
    if (strcmp(n, "ehls_test:slot_kept/1") == 0) return &t_kept_nif;
    return NULL;
}
