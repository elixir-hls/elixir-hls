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

/* host test only: the cycle counter the NIF module's slices count (ehls_nif_module.h), a model: 100 at each look
   (1 a microsecond) */
#include <stdint.h>
#include "ehls_nif.h"
static uint32_t m_cyc;
static uint32_t m_cycles(void) { return m_cyc += 100; }
static const struct ehls_platform_clock m_clock = { m_cycles, 1 };
const struct ehls_platform_clock *ehls_platform_clock(void) { return &m_clock; }

/* host test only: the runtime's test hook (ehls_nif.c, EHLS_HOST_TEST) as a NIF
     ehls_test:mode(N)           ehls_test_mode (bit 0: binary_part/3 collects) */
#include <context.h>
#include <defaultatoms.h>
#include <term.h>
extern int ehls_test_mode;
static term t_mode(Context *ctx, int argc, term argv[]) { (void) ctx; (void) argc; ehls_test_mode = term_to_int(argv[0]); return OK_ATOM; }
static const struct Nif t_mode_nif = { .base.type = NIFFunctionType, .nif_ptr = t_mode };
static const struct Nif *ehls_test_get_nif(const char *n)
{
    if (strcmp(n, "ehls_test:mode/1") == 0) return &t_mode_nif;
    return NULL;
}
