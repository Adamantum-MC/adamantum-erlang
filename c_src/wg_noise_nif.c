/*
 * Pure C99 Erlang NIF accelerator for Minecraft 26.2 density-router
 * chunk evaluation (wg_noise_nif).
 *
 * Implements vanilla ImprovedNoise, PerlinNoise, NormalNoise, BlendedNoise,
 * and all 26 compiled wg_density AST node types in a dirty-CPU NIF that
 * produces bit-exact IEEE-754 big-endian float64 binaries conforming to
 * wg_noise_backend.
 */

#include <erl_nif.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

/* ------------------------------------------------------------------ */
/* Noise Primitives                                                   */
/* ------------------------------------------------------------------ */

typedef struct {
    double xo;
    double yo;
    double zo;
    uint8_t perm[256];
} ImprovedNoise;

typedef struct {
    ImprovedNoise imp;
    double input_factor;
    double amp_factor;
} OctaveEntry;

typedef struct {
    int count;
    OctaveEntry *entries;
} PerlinNoise;

typedef struct {
    double value_factor;
    PerlinNoise first;
    PerlinNoise second;
} NormalNoise;

typedef struct {
    int min_count;
    ImprovedNoise *min_octaves;
    int max_count;
    ImprovedNoise *max_octaves;
    int main_count;
    ImprovedNoise *main_octaves;
    double xz_mult;
    double y_mult;
    double xz_factor;
    double y_factor;
    double smear_scale_mult;
} BlendedNoise;

static inline double wrap_coord(double c) {
    return c - floor(c / 33554432.0 + 0.5) * 33554432.0;
}

static inline double fade(double t) {
    return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
}

static inline double lerp(double t, double a, double b) {
    return a + t * (b - a);
}

static inline double grad_dot(int hash, double x, double y, double z) {
    switch (hash & 15) {
        case 0:  return  x + y;
        case 1:  return -x + y;
        case 2:  return  x - y;
        case 3:  return -x - y;
        case 4:  return  x + z;
        case 5:  return -x + z;
        case 6:  return  x - z;
        case 7:  return -x - z;
        case 8:  return  y + z;
        case 9:  return -y + z;
        case 10: return  y - z;
        case 11: return -y - z;
        case 12: return  x + y;
        case 13: return -y + z;
        case 14: return -x + y;
        default: return -y - z;
    }
}

static double improved_sample(
    const ImprovedNoise *n,
    double x, double y, double z,
    double y_scale, double y_max
) {
    double d = x + n->xo;
    double e = y + n->yo;
    double f = z + n->zo;
    int64_t i = (int64_t)floor(d);
    int64_t j = (int64_t)floor(e);
    int64_t k = (int64_t)floor(f);
    double g = d - (double)i;
    double h = e - (double)j;
    double l = f - (double)k;
    double h_smear = h;
    if (y_scale != 0.0) {
        double m = (y_max >= 0.0 && y_max < h) ? y_max : h;
        h_smear = h - floor(m / y_scale + 1.0e-7) * y_scale;
    }

    const uint8_t *perm = n->perm;
    int N = perm[i & 255];
    int O = perm[(i + 1) & 255];
    int P = perm[(N + j) & 255];
    int Q = perm[(N + j + 1) & 255];
    int R = perm[(O + j) & 255];
    int S = perm[(O + j + 1) & 255];

    double d000 = grad_dot(perm[(P + k) & 255],     g,       h_smear,       l);
    double d100 = grad_dot(perm[(R + k) & 255],     g - 1.0, h_smear,       l);
    double d010 = grad_dot(perm[(Q + k) & 255],     g,       h_smear - 1.0, l);
    double d110 = grad_dot(perm[(S + k) & 255],     g - 1.0, h_smear - 1.0, l);
    double d001 = grad_dot(perm[(P + k + 1) & 255], g,       h_smear,       l - 1.0);
    double d101 = grad_dot(perm[(R + k + 1) & 255], g - 1.0, h_smear,       l - 1.0);
    double d011 = grad_dot(perm[(Q + k + 1) & 255], g,       h_smear - 1.0, l - 1.0);
    double d111 = grad_dot(perm[(S + k + 1) & 255], g - 1.0, h_smear - 1.0, l - 1.0);

    double fx = fade(g);
    double fy = fade(h);
    double fz = fade(l);

    double x00 = lerp(fx, d000, d100);
    double x10 = lerp(fx, d010, d110);
    double x01 = lerp(fx, d001, d101);
    double x11 = lerp(fx, d011, d111);
    double y0 = lerp(fy, x00, x10);
    double y1 = lerp(fy, x01, x11);
    return lerp(fz, y0, y1);
}

static double perlin_sample(const PerlinNoise *p, double x, double y, double z) {
    double acc = 0.0;
    for (int i = 0; i < p->count; i++) {
        const OctaveEntry *oct = &p->entries[i];
        double sx = wrap_coord(x * oct->input_factor);
        double sy = wrap_coord(y * oct->input_factor);
        double sz = wrap_coord(z * oct->input_factor);
        acc += oct->amp_factor * improved_sample(&oct->imp, sx, sy, sz, 0.0, 0.0);
    }
    return acc;
}

static double normal_sample(const NormalNoise *n, double x, double y, double z) {
    double v1 = perlin_sample(&n->first, x, y, z);
    double v2 = perlin_sample(&n->second,
                              x * 1.0181268882175227,
                              y * 1.0181268882175227,
                              z * 1.0181268882175227);
    return (v1 + v2) * n->value_factor;
}

static double eval_blended_octaves(
    const ImprovedNoise *octs, int count,
    double x, double y, double z,
    double y_smear_scale, double y_max_base
) {
    double scale = 1.0;
    double acc = 0.0;
    for (int i = 0; i < count; i++) {
        double sx = wrap_coord(x * scale);
        double sy = wrap_coord(y * scale);
        double sz = wrap_coord(z * scale);
        double s = improved_sample(&octs[i], sx, sy, sz, y_smear_scale * scale, y_max_base * scale);
        acc += s / scale;
        scale *= 0.5;
    }
    return acc;
}

static double blended_sample(const BlendedNoise *b, double x, double y, double z) {
    double d = x * b->xz_mult;
    double e = y * b->y_mult;
    double f = z * b->xz_mult;
    double g = d / b->xz_factor;
    double h = e / b->y_factor;
    double i = f / b->xz_factor;
    double j = b->y_mult * b->smear_scale_mult;
    double k = j / b->y_factor;

    double main_val = eval_blended_octaves(b->main_octaves, b->main_count, g, h, i, k, h);
    double selector = (main_val / 10.0 + 1.0) / 2.0;
    double min_val = (selector < 1.0)
        ? eval_blended_octaves(b->min_octaves, b->min_count, d, e, f, j, e) / 512.0
        : 0.0;
    double max_val = (selector > 0.0)
        ? eval_blended_octaves(b->max_octaves, b->max_count, d, e, f, j, e) / 512.0
        : 0.0;
    double blended;
    if (selector < 0.0) blended = min_val;
    else if (selector > 1.0) blended = max_val;
    else blended = min_val + selector * (max_val - min_val);
    return blended / 128.0;
}

/* ------------------------------------------------------------------ */
/* Density AST Representation                                         */
/* ------------------------------------------------------------------ */

typedef enum {
    OP_CONST = 0,
    OP_ADD,
    OP_MUL,
    OP_MIN,
    OP_MAX,
    OP_ABS,
    OP_SQUARE,
    OP_CUBE,
    OP_HALF_NEG,
    OP_QUARTER_NEG,
    OP_SQUEEZE,
    OP_INVERT,
    OP_CLAMP,
    OP_Y_GRADIENT,
    OP_RANGE_CHOICE,
    OP_INTERVAL_SELECT,
    OP_NOISE,
    OP_SHIFTED_NOISE,
    OP_SHIFT_A,
    OP_SHIFT_B,
    OP_BLENDED_NOISE,
    OP_SPLINE,
    OP_FIND_TOP_SURFACE,
    OP_FLAT_CACHE,
    OP_CACHE_2D,
    OP_CACHE_ONCE
} DensityOp;

typedef struct {
    int is_const;
    double const_val;
    int spline_idx;
} SplineVal;

typedef struct {
    int coord_node;
    int count;
    double *locs;
    double *derivs;
    SplineVal *vals;
} SplineDef;

typedef struct {
    DensityOp op;
    int a;
    int b;
    int c;
    int d;
    double f0;
    double f1;
    double f2;
    double f3;
    int64_t i0;
    int64_t i1;
    int extra_idx;
    int extra_count;
    double *thresholds;
    int *branches;
} DensityNode;

typedef struct {
    DensityNode *nodes;
    int node_count;
    int node_cap;

    SplineDef *splines;
    int spline_count;
    int spline_cap;

    NormalNoise *noises;
    int noise_count;
    int noise_cap;

    BlendedNoise *blended;
    int blended_count;
    int blended_cap;

    int max_cache_id;
    int root_final;
    int root_prelim;
    int root_barrier;
    int root_flood;
    int root_spread;
    int root_lava;
    int root_vein_toggle;
    int root_vein_ridged;
    int root_vein_gap;
} RouterRes;

static ErlNifResourceType *ROUTER_RES_TYPE = NULL;

static void free_perlin(PerlinNoise *p) {
    free(p->entries);
    p->entries = NULL;
    p->count = 0;
}

static void router_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    RouterRes *r = (RouterRes *)obj;
    for (int i = 0; i < r->node_count; i++) {
        free(r->nodes[i].thresholds);
        free(r->nodes[i].branches);
    }
    free(r->nodes);
    for (int i = 0; i < r->spline_count; i++) {
        free(r->splines[i].locs);
        free(r->splines[i].derivs);
        free(r->splines[i].vals);
    }
    free(r->splines);
    for (int i = 0; i < r->noise_count; i++) {
        free_perlin(&r->noises[i].first);
        free_perlin(&r->noises[i].second);
    }
    free(r->noises);
    for (int i = 0; i < r->blended_count; i++) {
        free(r->blended[i].min_octaves);
        free(r->blended[i].max_octaves);
        free(r->blended[i].main_octaves);
    }
    free(r->blended);
}

/* Term Parsing Helpers

static int get_number(ErlNifEnv *env, ERL_NIF_TERM term, double *out) {
    if (enif_get_double(env, term, out)) return 1;
    ErlNifSInt64 iv;
    if (enif_get_int64(env, term, &iv)) {
        *out = (double)iv;
        return 1;
    }
    return 0;
}

static int parse_improved(ErlNifEnv *env, ERL_NIF_TERM term, ImprovedNoise *out) {
    const ERL_NIF_TERM *elems;
    int arity;
    if (!enif_get_tuple(env, term, &arity, &elems) || arity != 4) return 0;
    if (!get_number(env, elems[0], &out->xo)) return 0;
    if (!get_number(env, elems[1], &out->yo)) return 0;
    if (!get_number(env, elems[2], &out->zo)) return 0;
    const ERL_NIF_TERM *perm_elems;
    int perm_arity;
    if (!enif_get_tuple(env, elems[3], &perm_arity, &perm_elems) || perm_arity != 256) return 0;
    for (int i = 0; i < 256; i++) {
        int v;
        if (!enif_get_int(env, perm_elems[i], &v)) return 0;
        out->perm[i] = (uint8_t)(v & 255);
    }
    return 1;
}

static int parse_perlin(ErlNifEnv *env, ERL_NIF_TERM list, PerlinNoise *out) {
    unsigned len = 0;
    if (!enif_get_list_length(env, list, &len)) return 0;
    out->count = (int)len;
    out->entries = len > 0 ? (OctaveEntry *)calloc(len, sizeof(OctaveEntry)) : NULL;
    ERL_NIF_TERM cur = list;
    ERL_NIF_TERM head, tail;
    int idx = 0;
    while (enif_get_list_cell(env, cur, &head, &tail)) {
        const ERL_NIF_TERM *elems;
        int arity;
        if (!enif_get_tuple(env, head, &arity, &elems) || arity != 3) return 0;
        if (!parse_improved(env, elems[0], &out->entries[idx].imp)) return 0;
        if (!get_number(env, elems[1], &out->entries[idx].input_factor)) return 0;
        if (!get_number(env, elems[2], &out->entries[idx].amp_factor)) return 0;
        idx++;
        cur = tail;
    }
    return 1;
}

static int add_normal_noise(ErlNifEnv *env, ERL_NIF_TERM term, RouterRes *r) {
    const ERL_NIF_TERM *elems;
    int arity;
    if (!enif_get_tuple(env, term, &arity, &elems) || arity != 3) return -1;
    if (r->noise_count == r->noise_cap) {
        r->noise_cap = r->noise_cap ? r->noise_cap * 2 : 32;
        r->noises = (NormalNoise *)realloc(r->noises, (size_t)r->noise_cap * sizeof(NormalNoise));
    }
    NormalNoise *nn = &r->noises[r->noise_count];
    memset(nn, 0, sizeof(*nn));
    if (!get_number(env, elems[0], &nn->value_factor)) return -1;
    if (!parse_perlin(env, elems[1], &nn->first)) return -1;
    if (!parse_perlin(env, elems[2], &nn->second)) return -1;
    return r->noise_count++;
}

static int parse_improved_list(ErlNifEnv *env, ERL_NIF_TERM list, ImprovedNoise **out, int *out_count) {
    unsigned len = 0;
    if (!enif_get_list_length(env, list, &len)) return 0;
    *out_count = (int)len;
    *out = len > 0 ? (ImprovedNoise *)calloc(len, sizeof(ImprovedNoise)) : NULL;
    ERL_NIF_TERM cur = list;
    ERL_NIF_TERM head, tail;
    int idx = 0;
    while (enif_get_list_cell(env, cur, &head, &tail)) {
        if (!parse_improved(env, head, &(*out)[idx])) return 0;
        idx++;
        cur = tail;
    }
    return 1;
}

static int add_blended_noise(ErlNifEnv *env, ERL_NIF_TERM term, RouterRes *r) {
    const ERL_NIF_TERM *elems;
    int arity;
    if (!enif_get_tuple(env, term, &arity, &elems) || arity != 8) return -1;
    if (r->blended_count == r->blended_cap) {
        r->blended_cap = r->blended_cap ? r->blended_cap * 2 : 8;
        r->blended = (BlendedNoise *)realloc(r->blended, (size_t)r->blended_cap * sizeof(BlendedNoise));
    }
    BlendedNoise *bn = &r->blended[r->blended_count];
    memset(bn, 0, sizeof(*bn));
    if (!parse_improved_list(env, elems[0], &bn->min_octaves, &bn->min_count)) return -1;
    if (!parse_improved_list(env, elems[1], &bn->max_octaves, &bn->max_count)) return -1;
    if (!parse_improved_list(env, elems[2], &bn->main_octaves, &bn->main_count)) return -1;
    if (!get_number(env, elems[3], &bn->xz_mult)) return -1;
    if (!get_number(env, elems[4], &bn->y_mult)) return -1;
    if (!get_number(env, elems[5], &bn->xz_factor)) return -1;
    if (!get_number(env, elems[6], &bn->y_factor)) return -1;
    if (!get_number(env, elems[7], &bn->smear_scale_mult)) return -1;
    return r->blended_count++;
}

static int alloc_node(RouterRes *r) {
    if (r->node_count == r->node_cap) {
        r->node_cap = r->node_cap ? r->node_cap * 2 : 128;
        r->nodes = (DensityNode *)realloc(r->nodes, (size_t)r->node_cap * sizeof(DensityNode));
    }
    int idx = r->node_count++;
    memset(&r->nodes[idx], 0, sizeof(DensityNode));
    return idx;
}

static int parse_ast(ErlNifEnv *env, ERL_NIF_TERM term, RouterRes *r);

static int parse_spline(ErlNifEnv *env, ERL_NIF_TERM coord_term, ERL_NIF_TERM locs_term, ERL_NIF_TERM vals_term, ERL_NIF_TERM derivs_term, RouterRes *r) {
    int coord_node = parse_ast(env, coord_term, r);
    if (coord_node < 0) return -1;

    const ERL_NIF_TERM *locs_e, *vals_e, *derivs_e;
    int locs_n, vals_n, derivs_n;
    if (!enif_get_tuple(env, locs_term, &locs_n, &locs_e)) return -1;
    if (!enif_get_tuple(env, vals_term, &vals_n, &vals_e)) return -1;
    if (!enif_get_tuple(env, derivs_term, &derivs_n, &derivs_e)) return -1;
    if (locs_n != vals_n || locs_n != derivs_n || locs_n <= 0) return -1;

    if (r->spline_count == r->spline_cap) {
        r->spline_cap = r->spline_cap ? r->spline_cap * 2 : 32;
        r->splines = (SplineDef *)realloc(r->splines, (size_t)r->spline_cap * sizeof(SplineDef));
    }
    int s_idx = r->spline_count++;
    SplineDef *sp = &r->splines[s_idx];
    sp->coord_node = coord_node;
    sp->count = locs_n;
    sp->locs = (double *)calloc((size_t)locs_n, sizeof(double));
    sp->derivs = (double *)calloc((size_t)locs_n, sizeof(double));
    sp->vals = (SplineVal *)calloc((size_t)locs_n, sizeof(SplineVal));

    for (int i = 0; i < locs_n; i++) {
        if (!get_number(env, locs_e[i], &sp->locs[i])) return -1;
        if (!get_number(env, derivs_e[i], &sp->derivs[i])) return -1;

        const ERL_NIF_TERM *ve;
        int va;
        char vtag[32];
        if (!enif_get_tuple(env, vals_e[i], &va, &ve) || va < 2) return -1;
        if (!enif_get_atom(env, ve[0], vtag, sizeof(vtag), ERL_NIF_LATIN1)) return -1;
        if (strcmp(vtag, "const") == 0 && va == 2) {
            sp->vals[i].is_const = 1;
            if (!get_number(env, ve[1], &sp->vals[i].const_val)) return -1;
        } else if (strcmp(vtag, "nested") == 0 && va == 5) {
            sp->vals[i].is_const = 0;
            int nested_idx = parse_spline(env, ve[1], ve[2], ve[3], ve[4], r);
            if (nested_idx < 0) return -1;
            /* Re-acquire sp pointer after potential realloc */
            sp = &r->splines[s_idx];
            sp->vals[i].spline_idx = nested_idx;
        } else {
            return -1;
        }
    }
    return s_idx;
}

static int parse_ast(ErlNifEnv *env, ERL_NIF_TERM term, RouterRes *r) {
    const ERL_NIF_TERM *elems;
    int arity;
    char tag[64];
    if (!enif_get_tuple(env, term, &arity, &elems) || arity < 2) return -1;
    if (!enif_get_atom(env, elems[0], tag, sizeof(tag), ERL_NIF_LATIN1)) return -1;

    if (strcmp(tag, "const") == 0 && arity == 2) {
        double v;
        if (!get_number(env, elems[1], &v)) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_CONST;
        r->nodes[id].f0 = v;
        return id;
    }
    if ((strcmp(tag, "add") == 0 || strcmp(tag, "mul") == 0 ||
         strcmp(tag, "min") == 0 || strcmp(tag, "max") == 0) && arity == 3) {
        int a = parse_ast(env, elems[1], r);
        int b = parse_ast(env, elems[2], r);
        if (a < 0 || b < 0) return -1;
        int id = alloc_node(r);
        DensityNode *n = &r->nodes[id];
        n->op = strcmp(tag, "add") == 0 ? OP_ADD :
                strcmp(tag, "mul") == 0 ? OP_MUL :
                strcmp(tag, "min") == 0 ? OP_MIN : OP_MAX;
        n->a = a;
        n->b = b;
        return id;
    }
    if ((strcmp(tag, "abs") == 0 || strcmp(tag, "square") == 0 ||
         strcmp(tag, "cube") == 0 || strcmp(tag, "half_negative") == 0 ||
         strcmp(tag, "quarter_negative") == 0 || strcmp(tag, "squeeze") == 0 ||
         strcmp(tag, "invert") == 0) && arity == 2) {
        int a = parse_ast(env, elems[1], r);
        if (a < 0) return -1;
        int id = alloc_node(r);
        DensityNode *n = &r->nodes[id];
        n->op = strcmp(tag, "abs") == 0 ? OP_ABS :
                strcmp(tag, "square") == 0 ? OP_SQUARE :
                strcmp(tag, "cube") == 0 ? OP_CUBE :
                strcmp(tag, "half_negative") == 0 ? OP_HALF_NEG :
                strcmp(tag, "quarter_negative") == 0 ? OP_QUARTER_NEG :
                strcmp(tag, "squeeze") == 0 ? OP_SQUEEZE : OP_INVERT;
        n->a = a;
        return id;
    }
    if (strcmp(tag, "clamp") == 0 && arity == 4) {
        int a = parse_ast(env, elems[1], r);
        double f0, f1;
        if (a < 0 || !get_number(env, elems[2], &f0) || !get_number(env, elems[3], &f1)) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_CLAMP;
        r->nodes[id].a = a;
        r->nodes[id].f0 = f0;
        r->nodes[id].f1 = f1;
        return id;
    }
    if (strcmp(tag, "y_clamped_gradient") == 0 && arity == 5) {
        ErlNifSInt64 from_y, to_y;
        double from_v, to_v;
        if (!enif_get_int64(env, elems[1], &from_y) || !enif_get_int64(env, elems[2], &to_y) ||
            !get_number(env, elems[3], &from_v) || !get_number(env, elems[4], &to_v)) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_Y_GRADIENT;
        r->nodes[id].i0 = from_y;
        r->nodes[id].i1 = to_y;
        r->nodes[id].f0 = from_v;
        r->nodes[id].f1 = to_v;
        return id;
    }
    if (strcmp(tag, "range_choice") == 0 && arity == 6) {
        int a = parse_ast(env, elems[1], r);
        double f0, f1;
        int b = parse_ast(env, elems[4], r);
        int c = parse_ast(env, elems[5], r);
        if (a < 0 || b < 0 || c < 0 || !get_number(env, elems[2], &f0) || !get_number(env, elems[3], &f1)) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_RANGE_CHOICE;
        r->nodes[id].a = a;
        r->nodes[id].b = b;
        r->nodes[id].c = c;
        r->nodes[id].f0 = f0;
        r->nodes[id].f1 = f1;
        return id;
    }
    if (strcmp(tag, "interval_select") == 0 && arity == 4) {
        int a = parse_ast(env, elems[1], r);
        const ERL_NIF_TERM *th_e, *fn_e;
        int th_n, fn_n;
        if (a < 0 || !enif_get_tuple(env, elems[2], &th_n, &th_e) || !enif_get_tuple(env, elems[3], &fn_n, &fn_e)) return -1;
        if (fn_n != th_n + 1) return -1;
        double *thresholds = th_n > 0 ? (double *)calloc((size_t)th_n, sizeof(double)) : NULL;
        int *branches = (int *)calloc((size_t)fn_n, sizeof(int));
        for (int i = 0; i < th_n; i++) {
            if (!get_number(env, th_e[i], &thresholds[i])) {
                free(thresholds); free(branches); return -1;
            }
        }
        for (int i = 0; i < fn_n; i++) {
            branches[i] = parse_ast(env, fn_e[i], r);
            if (branches[i] < 0) {
                free(thresholds); free(branches); return -1;
            }
        }
        int id = alloc_node(r);
        r->nodes[id].op = OP_INTERVAL_SELECT;
        r->nodes[id].a = a;
        r->nodes[id].extra_count = th_n;
        r->nodes[id].thresholds = thresholds;
        r->nodes[id].branches = branches;
        return id;
    }
    if (strcmp(tag, "noise") == 0 && arity == 4) {
        int nidx = add_normal_noise(env, elems[1], r);
        double xz, y;
        if (nidx < 0 || !get_number(env, elems[2], &xz) || !get_number(env, elems[3], &y)) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_NOISE;
        r->nodes[id].extra_idx = nidx;
        r->nodes[id].f0 = xz;
        r->nodes[id].f1 = y;
        return id;
    }
    if (strcmp(tag, "shifted_noise") == 0 && arity == 7) {
        int nidx = add_normal_noise(env, elems[1], r);
        int sx = parse_ast(env, elems[2], r);
        int sy = parse_ast(env, elems[3], r);
        int sz = parse_ast(env, elems[4], r);
        double xz, y;
        if (nidx < 0 || sx < 0 || sy < 0 || sz < 0 ||
            !get_number(env, elems[5], &xz) || !get_number(env, elems[6], &y)) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_SHIFTED_NOISE;
        r->nodes[id].extra_idx = nidx;
        r->nodes[id].a = sx;
        r->nodes[id].b = sy;
        r->nodes[id].c = sz;
        r->nodes[id].f0 = xz;
        r->nodes[id].f1 = y;
        return id;
    }
    if ((strcmp(tag, "shift_a") == 0 || strcmp(tag, "shift_b") == 0) && arity == 2) {
        int nidx = add_normal_noise(env, elems[1], r);
        if (nidx < 0) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = (strcmp(tag, "shift_a") == 0) ? OP_SHIFT_A : OP_SHIFT_B;
        r->nodes[id].extra_idx = nidx;
        return id;
    }
    if (strcmp(tag, "old_blended_noise") == 0 && arity == 2) {
        int bidx = add_blended_noise(env, elems[1], r);
        if (bidx < 0) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_BLENDED_NOISE;
        r->nodes[id].extra_idx = bidx;
        return id;
    }
    if (strcmp(tag, "spline") == 0 && arity == 5) {
        int s_idx = parse_spline(env, elems[1], elems[2], elems[3], elems[4], r);
        if (s_idx < 0) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_SPLINE;
        r->nodes[id].extra_idx = s_idx;
        return id;
    }
    if (strcmp(tag, "find_top_surface") == 0 && arity == 5) {
        int a = parse_ast(env, elems[1], r);
        int b = parse_ast(env, elems[2], r);
        int c = parse_ast(env, elems[3], r);
        ErlNifSInt64 cell_h;
        if (a < 0 || b < 0 || c < 0 || !enif_get_int64(env, elems[4], &cell_h)) return -1;
        int id = alloc_node(r);
        r->nodes[id].op = OP_FIND_TOP_SURFACE;
        r->nodes[id].a = a;
        r->nodes[id].b = b;
        r->nodes[id].c = c;
        r->nodes[id].i0 = cell_h;
        return id;
    }
    if ((strcmp(tag, "flat_cache") == 0 || strcmp(tag, "cache_2d") == 0 || strcmp(tag, "cache_once") == 0) && arity == 3) {
        ErlNifSInt64 cid;
        if (!enif_get_int64(env, elems[1], &cid)) return -1;
        int a = parse_ast(env, elems[2], r);
        if (a < 0) return -1;
        if ((int)cid > r->max_cache_id) r->max_cache_id = (int)cid;
        int id = alloc_node(r);
        r->nodes[id].op = strcmp(tag, "flat_cache") == 0 ? OP_FLAT_CACHE :
                          strcmp(tag, "cache_2d") == 0 ? OP_CACHE_2D : OP_CACHE_ONCE;
        r->nodes[id].extra_idx = (int)cid;
        r->nodes[id].a = a;
        return id;
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* Runtime Cache & Evaluator                                          */
/* ------------------------------------------------------------------ */

#define CACHE2D_SIZE 4096
#define CACHE2D_MASK (CACHE2D_SIZE - 1)

typedef struct {
    int used;
    int cache_id;
    int64_t x;
    int64_t z;
    double val;
} Cache2DEntry;

typedef struct {
    const RouterRes *r;
    Cache2DEntry cache2d[CACHE2D_SIZE];
    int point_cap;
    int *point_epoch;
    double *point_val;
    int cur_epoch;
} EvalCtx;

static inline uint32_t hash_2d(int cid, int64_t x, int64_t z) {
    uint64_t h = ((uint64_t)(uint32_t)cid * 2654435761ULL) ^
                 ((uint64_t)x * 11400714819323198485ULL) ^
                 ((uint64_t)z * 14029467366897019727ULL);
    return (uint32_t)(h ^ (h >> 32)) & CACHE2D_MASK;
}

static int cache2d_get(const EvalCtx *ctx, int cid, int64_t x, int64_t z, double *out) {
    uint32_t idx = hash_2d(cid, x, z);
    for (int step = 0; step < CACHE2D_SIZE; step++) {
        const Cache2DEntry *e = &ctx->cache2d[(idx + step) & CACHE2D_MASK];
        if (!e->used) return 0;
        if (e->cache_id == cid && e->x == x && e->z == z) {
            *out = e->val;
            return 1;
        }
    }
    return 0;
}

static void cache2d_put(EvalCtx *ctx, int cid, int64_t x, int64_t z, double val) {
    uint32_t idx = hash_2d(cid, x, z);
    for (int step = 0; step < CACHE2D_SIZE; step++) {
        Cache2DEntry *e = &ctx->cache2d[(idx + step) & CACHE2D_MASK];
        if (!e->used || (e->cache_id == cid && e->x == x && e->z == z)) {
            e->used = 1;
            e->cache_id = cid;
            e->x = x;
            e->z = z;
            e->val = val;
            return;
        }
    }
}

static double eval_node(EvalCtx *ctx, int node_idx, int64_t x, int64_t y, int64_t z, int epoch);

static double eval_spline_idx(EvalCtx *ctx, int spline_idx, int64_t x, int64_t y, int64_t z, int epoch);

static inline double eval_spline_val(EvalCtx *ctx, const SplineVal *sv, int64_t x, int64_t y, int64_t z, int epoch) {
    if (sv->is_const) return sv->const_val;
    return eval_spline_idx(ctx, sv->spline_idx, x, y, z, epoch);
}

static double eval_spline_idx(EvalCtx *ctx, int spline_idx, int64_t x, int64_t y, int64_t z, int epoch) {
    const SplineDef *sp = &ctx->r->splines[spline_idx];
    double c = eval_node(ctx, sp->coord_node, x, y, z, epoch);
    int n = sp->count;
    double first_loc = sp->locs[0];
    double last_loc = sp->locs[n - 1];
    if (c < first_loc) {
        double v0 = eval_spline_val(ctx, &sp->vals[0], x, y, z, epoch);
        return v0 + sp->derivs[0] * (c - first_loc);
    }
    if (c > last_loc) {
        double vn = eval_spline_val(ctx, &sp->vals[n - 1], x, y, z, epoch);
        return vn + sp->derivs[n - 1] * (c - last_loc);
    }
    if (n == 1) {
        return eval_spline_val(ctx, &sp->vals[0], x, y, z, epoch);
    }
    int lo = 0;
    int hi = n - 1;
    while (lo < hi) {
        int mid = (lo + hi + 1) >> 1;
        if (sp->locs[mid] <= c) lo = mid;
        else hi = mid - 1;
    }
    if (lo == n - 1) {
        return eval_spline_val(ctx, &sp->vals[n - 1], x, y, z, epoch);
    }
    double loc0 = sp->locs[lo];
    double loc1 = sp->locs[lo + 1];
    double diff = loc1 - loc0;
    if (c == loc0 || diff == 0.0) {
        return eval_spline_val(ctx, &sp->vals[lo], x, y, z, epoch);
    }
    if (c == loc1) {
        return eval_spline_val(ctx, &sp->vals[lo + 1], x, y, z, epoch);
    }
    double v0 = eval_spline_val(ctx, &sp->vals[lo], x, y, z, epoch);
    double v1 = eval_spline_val(ctx, &sp->vals[lo + 1], x, y, z, epoch);
    double d0 = sp->derivs[lo];
    double d1 = sp->derivs[lo + 1];
    double t = (c - loc0) / diff;
    double p = d0 * diff - (v1 - v0);
    double q = -d1 * diff + (v1 - v0);
    return (v0 + t * (v1 - v0)) + t * (1.0 - t) * (p + t * (q - p));
}

static double eval_node(EvalCtx *ctx, int node_idx, int64_t x, int64_t y, int64_t z, int epoch) {
    const DensityNode *n = &ctx->r->nodes[node_idx];
    switch (n->op) {
        case OP_CONST:
            return n->f0;
        case OP_ADD:
            return eval_node(ctx, n->a, x, y, z, epoch) + eval_node(ctx, n->b, x, y, z, epoch);
        case OP_MUL: {
            double v1 = eval_node(ctx, n->a, x, y, z, epoch);
            if (v1 == 0.0) return 0.0;
            return v1 * eval_node(ctx, n->b, x, y, z, epoch);
        }
        case OP_MIN: {
            double v1 = eval_node(ctx, n->a, x, y, z, epoch);
            double v2 = eval_node(ctx, n->b, x, y, z, epoch);
            return v1 < v2 ? v1 : v2;
        }
        case OP_MAX: {
            double v1 = eval_node(ctx, n->a, x, y, z, epoch);
            double v2 = eval_node(ctx, n->b, x, y, z, epoch);
            return v1 > v2 ? v1 : v2;
        }
        case OP_ABS:
            return fabs(eval_node(ctx, n->a, x, y, z, epoch));
        case OP_SQUARE: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            return v * v;
        }
        case OP_CUBE: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            return v * v * v;
        }
        case OP_HALF_NEG: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            return v > 0.0 ? v : v * 0.5;
        }
        case OP_QUARTER_NEG: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            return v > 0.0 ? v : v * 0.25;
        }
        case OP_SQUEEZE: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            double c = v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);
            return c / 2.0 - (c * c * c) / 24.0;
        }
        case OP_INVERT: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            return v == 0.0 ? 0.0 : 1.0 / v;
        }
        case OP_CLAMP: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            if (v < n->f0) return n->f0;
            if (v > n->f1) return n->f1;
            return v;
        }
        case OP_Y_GRADIENT: {
            int64_t fy = n->i0;
            int64_t ty = n->i1;
            double fv = n->f0;
            double tv = n->f1;
            if (fy <= ty) {
                if (y <= fy) return fv;
                if (y >= ty) return tv;
                return fv + ((double)(y - fy) / (double)(ty - fy)) * (tv - fv);
            } else {
                if (y <= ty) return tv;
                if (y >= fy) return fv;
                return fv + ((double)(y - fy) / (double)(ty - fy)) * (tv - fv);
            }
        }
        case OP_RANGE_CHOICE: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            int br = (v >= n->f0 && v < n->f1) ? n->b : n->c;
            return eval_node(ctx, br, x, y, z, epoch);
        }
        case OP_INTERVAL_SELECT: {
            double v = eval_node(ctx, n->a, x, y, z, epoch);
            int idx = 0;
            while (idx < n->extra_count && !(v < n->thresholds[idx])) {
                idx++;
            }
            return eval_node(ctx, n->branches[idx], x, y, z, epoch);
        }
        case OP_NOISE:
            return normal_sample(&ctx->r->noises[n->extra_idx],
                                 (double)x * n->f0, (double)y * n->f1, (double)z * n->f0);
        case OP_SHIFTED_NOISE: {
            double sx = eval_node(ctx, n->a, x, y, z, epoch);
            double sy = eval_node(ctx, n->b, x, y, z, epoch);
            double sz = eval_node(ctx, n->c, x, y, z, epoch);
            return normal_sample(&ctx->r->noises[n->extra_idx],
                                 (double)x * n->f0 + sx,
                                 (double)y * n->f1 + sy,
                                 (double)z * n->f0 + sz);
        }
        case OP_SHIFT_A:
            return normal_sample(&ctx->r->noises[n->extra_idx], (double)x * 0.25, 0.0, (double)z * 0.25) * 4.0;
        case OP_SHIFT_B:
            return normal_sample(&ctx->r->noises[n->extra_idx], (double)z * 0.25, (double)x * 0.25, 0.0) * 4.0;
        case OP_BLENDED_NOISE:
            return blended_sample(&ctx->r->blended[n->extra_idx], (double)x, (double)y, (double)z);
        case OP_SPLINE:
            return eval_spline_idx(ctx, n->extra_idx, x, y, z, epoch);
        case OP_FIND_TOP_SURFACE: {
            double upper = eval_node(ctx, n->b, x, 0, z, epoch);
            double lower = eval_node(ctx, n->c, x, 0, z, epoch);
            int64_t cell_h = n->i0;
            int64_t top_y = (int64_t)floor(upper / (double)cell_h) * cell_h;
            int64_t lower_y = (int64_t)floor(lower);
            for (int64_t cy = top_y; cy >= lower_y; cy -= cell_h) {
                /* Fresh point cache per Y probe while preserving outer PointCache */
                int inner_epoch = ++ctx->cur_epoch;
                double d = eval_node(ctx, n->a, x, cy, z, inner_epoch);
                if (d > 0.0) return (double)cy;
            }
            return (double)lower_y;
        }
        case OP_FLAT_CACHE: {
            int64_t qx = x & ~(int64_t)3;
            int64_t qz = z & ~(int64_t)3;
            double cached;
            if (cache2d_get(ctx, n->extra_idx, qx, qz, &cached)) return cached;
            int inner_epoch = ++ctx->cur_epoch;
            double val = eval_node(ctx, n->a, qx, 0, qz, inner_epoch);
            cache2d_put(ctx, n->extra_idx, qx, qz, val);
            return val;
        }
        case OP_CACHE_2D: {
            double cached;
            if (cache2d_get(ctx, n->extra_idx, x, z, &cached)) return cached;
            int inner_epoch = ++ctx->cur_epoch;
            double val = eval_node(ctx, n->a, x, y, z, inner_epoch);
            cache2d_put(ctx, n->extra_idx, x, z, val);
            return val;
        }
        case OP_CACHE_ONCE: {
            int cid = n->extra_idx;
            if (epoch > 0 && cid < ctx->point_cap && ctx->point_epoch[cid] == epoch) {
                return ctx->point_val[cid];
            }
            double val = eval_node(ctx, n->a, x, y, z, epoch);
            if (epoch > 0 && cid < ctx->point_cap) {
                ctx->point_epoch[cid] = epoch;
                ctx->point_val[cid] = val;
            }
            return val;
        }
    }
    return 0.0;
}

static inline void write_be_double(uint8_t *dst, double val) {
    uint64_t bits;
    memcpy(&bits, &val, sizeof(bits));
    dst[0] = (uint8_t)(bits >> 56);
    dst[1] = (uint8_t)(bits >> 48);
    dst[2] = (uint8_t)(bits >> 40);
    dst[3] = (uint8_t)(bits >> 32);
    dst[4] = (uint8_t)(bits >> 24);
    dst[5] = (uint8_t)(bits >> 16);
    dst[6] = (uint8_t)(bits >> 8);
    dst[7] = (uint8_t)(bits);
}

/* ------------------------------------------------------------------ */
/* NIF Entrypoints                                                    */
/* ------------------------------------------------------------------ */

static ERL_NIF_TERM compile_router_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 1) return enif_make_badarg(env);
    const ERL_NIF_TERM *elems;
    int arity;
    if (!enif_get_tuple(env, argv[0], &arity, &elems) || arity != 9) {
        return enif_make_badarg(env);
    }
    RouterRes *r = (RouterRes *)enif_alloc_resource(ROUTER_RES_TYPE, sizeof(RouterRes));
    memset(r, 0, sizeof(RouterRes));

    r->root_final       = parse_ast(env, elems[0], r);
    r->root_prelim      = parse_ast(env, elems[1], r);
    r->root_barrier     = parse_ast(env, elems[2], r);
    r->root_flood       = parse_ast(env, elems[3], r);
    r->root_spread      = parse_ast(env, elems[4], r);
    r->root_lava        = parse_ast(env, elems[5], r);
    r->root_vein_toggle = parse_ast(env, elems[6], r);
    r->root_vein_ridged = parse_ast(env, elems[7], r);
    r->root_vein_gap    = parse_ast(env, elems[8], r);

    if (r->root_final < 0 || r->root_prelim < 0 || r->root_barrier < 0 ||
        r->root_flood < 0 || r->root_spread < 0 || r->root_lava < 0 ||
        r->root_vein_toggle < 0 || r->root_vein_ridged < 0 || r->root_vein_gap < 0) {
        enif_release_resource(r);
        return enif_make_badarg(env);
    }

    ERL_NIF_TERM res_term = enif_make_resource(env, r);
    enif_release_resource(r);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), res_term);
}

static ERL_NIF_TERM eval_chunk_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 10) return enif_make_badarg(env);
    RouterRes *r = NULL;
    if (!enif_get_resource(env, argv[0], ROUTER_RES_TYPE, (void **)&r)) {
        return enif_make_badarg(env);
    }
    ErlNifSInt64 base_x, base_z, min_y;
    int corner_xz, corner_y, cell_w, cell_h;
    char aq_atom[16], vein_atom[16];
    if (!enif_get_int64(env, argv[1], &base_x) ||
        !enif_get_int64(env, argv[2], &base_z) ||
        !enif_get_int(env, argv[3], &corner_xz) ||
        !enif_get_int(env, argv[4], &corner_y) ||
        !enif_get_int64(env, argv[5], &min_y) ||
        !enif_get_int(env, argv[6], &cell_w) ||
        !enif_get_int(env, argv[7], &cell_h) ||
        !enif_get_atom(env, argv[8], aq_atom, sizeof(aq_atom), ERL_NIF_LATIN1) ||
        !enif_get_atom(env, argv[9], vein_atom, sizeof(vein_atom), ERL_NIF_LATIN1)) {
        return enif_make_badarg(env);
    }
    if (corner_xz <= 0 || corner_y <= 0 || cell_w <= 0 || cell_h <= 0) {
        return enif_make_badarg(env);
    }
    int aq_en = (strcmp(aq_atom, "true") == 0);
    int vein_en = (strcmp(vein_atom, "true") == 0);

    size_t grid_count = (size_t)corner_xz * (size_t)corner_xz * (size_t)corner_y;
    size_t grid_bytes = grid_count * 8;
    size_t surf_bytes = (size_t)corner_xz * (size_t)corner_xz * 8;

    ERL_NIF_TERM t_density, t_prelim, t_barrier, t_flood, t_spread, t_lava, t_vt, t_vr, t_vg;
    uint8_t *b_density = enif_make_new_binary(env, grid_bytes, &t_density);
    uint8_t *b_prelim  = enif_make_new_binary(env, surf_bytes, &t_prelim);
    uint8_t *b_barrier = enif_make_new_binary(env, aq_en ? grid_bytes : 0, &t_barrier);
    uint8_t *b_flood   = enif_make_new_binary(env, aq_en ? grid_bytes : 0, &t_flood);
    uint8_t *b_spread  = enif_make_new_binary(env, aq_en ? grid_bytes : 0, &t_spread);
    uint8_t *b_lava    = enif_make_new_binary(env, aq_en ? grid_bytes : 0, &t_lava);
    uint8_t *b_vt      = enif_make_new_binary(env, vein_en ? grid_bytes : 0, &t_vt);
    uint8_t *b_vr      = enif_make_new_binary(env, vein_en ? grid_bytes : 0, &t_vr);
    uint8_t *b_vg      = enif_make_new_binary(env, vein_en ? grid_bytes : 0, &t_vg);

    EvalCtx *ctx = (EvalCtx *)calloc(1, sizeof(EvalCtx));
    ctx->r = r;
    ctx->point_cap = r->max_cache_id + 16;
    ctx->point_epoch = (int *)calloc((size_t)ctx->point_cap, sizeof(int));
    ctx->point_val = (double *)calloc((size_t)ctx->point_cap, sizeof(double));
    ctx->cur_epoch = 0;

    size_t surf_idx = 0;
    size_t grid_idx = 0;
    for (int cx = 0; cx < corner_xz; cx++) {
        int64_t world_x = base_x + (int64_t)cx * cell_w;
        for (int cz = 0; cz < corner_xz; cz++) {
            int64_t world_z = base_z + (int64_t)cz * cell_w;
            int prelim_epoch = ++ctx->cur_epoch;
            double prelim_val = eval_node(ctx, r->root_prelim, world_x, 0, world_z, prelim_epoch);
            write_be_double(b_prelim + surf_idx * 8, prelim_val);
            surf_idx++;

            for (int cy = 0; cy < corner_y; cy++) {
                int64_t world_y = min_y + (int64_t)cy * cell_h;
                int pt_epoch = (world_y == 0) ? prelim_epoch : (++ctx->cur_epoch);

                double d_val = eval_node(ctx, r->root_final, world_x, world_y, world_z, pt_epoch);
                write_be_double(b_density + grid_idx * 8, d_val);

                if (aq_en) {
                    write_be_double(b_barrier + grid_idx * 8, eval_node(ctx, r->root_barrier, world_x, world_y, world_z, pt_epoch));
                    write_be_double(b_flood   + grid_idx * 8, eval_node(ctx, r->root_flood,   world_x, world_y, world_z, pt_epoch));
                    write_be_double(b_spread  + grid_idx * 8, eval_node(ctx, r->root_spread,  world_x, world_y, world_z, pt_epoch));
                    write_be_double(b_lava    + grid_idx * 8, eval_node(ctx, r->root_lava,    world_x, world_y, world_z, pt_epoch));
                }
                if (vein_en) {
                    write_be_double(b_vt + grid_idx * 8, eval_node(ctx, r->root_vein_toggle, world_x, world_y, world_z, pt_epoch));
                    write_be_double(b_vr + grid_idx * 8, eval_node(ctx, r->root_vein_ridged, world_x, world_y, world_z, pt_epoch));
                    double vg_val = (world_y >= -60 && world_y <= 50)
                        ? eval_node(ctx, r->root_vein_gap, world_x, world_y, world_z, pt_epoch)
                        : 0.0;
                    write_be_double(b_vg + grid_idx * 8, vg_val);
                }
                grid_idx++;
            }
        }
    }

    free(ctx->point_epoch);
    free(ctx->point_val);
    free(ctx);

    ERL_NIF_TERM ret[9] = {t_density, t_prelim, t_barrier, t_flood, t_spread, t_lava, t_vt, t_vr, t_vg};
    return enif_make_tuple_from_array(env, ret, 9);
}

static int on_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;
    ROUTER_RES_TYPE = enif_open_resource_type(
        env, NULL, "wg_noise_router", router_dtor, ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL
    );
    return ROUTER_RES_TYPE ? 0 : -1;
}

static ErlNifFunc nif_funcs[] = {
    {"compile_router_nif", 1, compile_router_nif, 0},
    {"eval_chunk_nif",     10, eval_chunk_nif, ERL_NIF_DIRTY_JOB_CPU_BOUND}
};

ERL_NIF_INIT(wg_noise_nif, nif_funcs, on_load, NULL, NULL, NULL)
