/* Decoder WebP animato in streaming (1 fotogramma alla volta, #72),
 * compilato sopra libwebp 1.5.0 (demux/anim_decode.c + demux/demux.c).
 * Nessun array di tutti i fotogrammi: libwebp mantiene un solo canvas RGBA
 * interno e restituisce un fotogramma a ogni chiamata a zuer_webp_anim_next. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "webp/decode.h"
#include "webp/demux.h"

typedef struct {
    WebPAnimDecoder *dec;
    uint32_t width;
    uint32_t height;
    int prev_ts;
    int has_alpha;
} ZuerWebpAnim;

void *zuer_webp_anim_open(
    const uint8_t *data,
    size_t len,
    uint32_t max_dim,
    size_t max_canvas_bytes,
    uint32_t *out_w,
    uint32_t *out_h,
    uint32_t *out_frames,
    uint32_t *out_loops,
    int *out_has_alpha
) {
    if (!data || len < 16) return NULL;
    WebPBitstreamFeatures feat;
    if (WebPGetFeatures(data, len, &feat) != VP8_STATUS_OK) return NULL;
    if (!feat.has_animation || feat.width <= 0 || feat.height <= 0) return NULL;
    if ((uint32_t)feat.width > max_dim || (uint32_t)feat.height > max_dim) return NULL;
    size_t canvas_bytes = (size_t)feat.width * (size_t)feat.height * 4;
    if (canvas_bytes == 0 || canvas_bytes > max_canvas_bytes) return NULL;

    WebPAnimDecoderOptions opts;
    if (!WebPAnimDecoderOptionsInit(&opts)) return NULL;
    opts.color_mode = MODE_RGBA;
    opts.use_threads = 0;

    WebPData wd = { data, len };
    WebPAnimDecoder *dec = WebPAnimDecoderNew(&wd, &opts);
    if (!dec) return NULL;

    WebPAnimInfo info;
    if (!WebPAnimDecoderGetInfo(dec, &info) || info.frame_count <= 1 ||
        info.canvas_width == 0 || info.canvas_height == 0 ||
        info.canvas_width > max_dim || info.canvas_height > max_dim ||
        (size_t)info.canvas_width * (size_t)info.canvas_height * 4 > max_canvas_bytes) {
        WebPAnimDecoderDelete(dec);
        return NULL;
    }

    ZuerWebpAnim *ctx = (ZuerWebpAnim *)malloc(sizeof(ZuerWebpAnim));
    if (!ctx) {
        WebPAnimDecoderDelete(dec);
        return NULL;
    }
    ctx->dec = dec;
    ctx->width = info.canvas_width;
    ctx->height = info.canvas_height;
    ctx->prev_ts = 0;
    ctx->has_alpha = feat.has_alpha ? 1 : 0;

    *out_w = info.canvas_width;
    *out_h = info.canvas_height;
    *out_frames = info.frame_count;
    *out_loops = info.loop_count;
    *out_has_alpha = ctx->has_alpha;
    return ctx;
}

/* Decodifica il prossimo fotogramma nel buffer dst_rgba (RGBA8 non premoltiplicato).
 * Ritorna: 1 = frame copiato, 0 = fine ciclo, -1 = errore. */
int zuer_webp_anim_next(void *p, uint8_t *dst_rgba, size_t dst_cap, uint32_t *out_delay_ms) {
    ZuerWebpAnim *ctx = (ZuerWebpAnim *)p;
    if (!ctx || !ctx->dec) return -1;
    size_t need = (size_t)ctx->width * (size_t)ctx->height * 4;
    if (dst_cap < need) return -1;
    if (!WebPAnimDecoderHasMoreFrames(ctx->dec)) return 0;

    uint8_t *buf = NULL;
    int ts = 0;
    if (!WebPAnimDecoderGetNext(ctx->dec, &buf, &ts) || !buf) return -1;

    int delta = ts - ctx->prev_ts;
    if (delta < 0) delta = 0;
    ctx->prev_ts = ts;
    *out_delay_ms = (uint32_t)delta;

    memcpy(dst_rgba, buf, need);
    return 1;
}

void zuer_webp_anim_reset(void *p) {
    ZuerWebpAnim *ctx = (ZuerWebpAnim *)p;
    if (!ctx || !ctx->dec) return;
    WebPAnimDecoderReset(ctx->dec);
    ctx->prev_ts = 0;
}

void zuer_webp_anim_close(void *p) {
    ZuerWebpAnim *ctx = (ZuerWebpAnim *)p;
    if (!ctx) return;
    if (ctx->dec) WebPAnimDecoderDelete(ctx->dec);
    free(ctx);
}
