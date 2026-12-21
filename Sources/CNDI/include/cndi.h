// Carregador mínimo da biblioteca NDI (libndi.dylib) por dlopen.
// As estruturas abaixo seguem o layout binário do NDI SDK v5/v6
// (enums do SDK têm 4 bytes; as unions foram substituídas pelo primeiro membro).
#ifndef CNDI_H
#define CNDI_H

#include <stdint.h>
#include <stdbool.h>

typedef struct NDIlib_source_t {
    const char* p_ndi_name;
    const char* p_url_address;
} NDIlib_source_t;

typedef struct NDIlib_find_create_t {
    bool show_local_sources;
    const char* p_groups;
    const char* p_extra_ips;
} NDIlib_find_create_t;

typedef struct NDIlib_recv_create_v3_t {
    NDIlib_source_t source_to_connect_to;
    int32_t color_format;      // 1 = UYVY_BGRA
    int32_t bandwidth;         // 0 = lowest (proxy), 100 = highest
    bool allow_video_fields;
    const char* p_ndi_recv_name;
} NDIlib_recv_create_v3_t;

typedef struct NDIlib_video_frame_v2_t {
    int xres;
    int yres;
    uint32_t FourCC;
    int frame_rate_N;
    int frame_rate_D;
    float picture_aspect_ratio;
    int32_t frame_format_type;
    int64_t timecode;
    uint8_t* p_data;
    int line_stride_in_bytes;
    const char* p_metadata;
    int64_t timestamp;
} NDIlib_video_frame_v2_t;

typedef struct NDIlib_audio_frame_v3_t {
    int sample_rate;
    int no_channels;
    int no_samples;
    int64_t timecode;
    uint32_t FourCC;
    uint8_t* p_data;
    int channel_stride_in_bytes;
    const char* p_metadata;
    int64_t timestamp;
} NDIlib_audio_frame_v3_t;

typedef struct NDIlib_metadata_frame_t {
    int length;
    int64_t timecode;
    char* p_data;
} NDIlib_metadata_frame_t;

typedef struct NDIlib_recv_performance_t {
    int64_t video_frames;
    int64_t audio_frames;
    int64_t metadata_frames;
} NDIlib_recv_performance_t;

// Tipos de quadro retornados por cndi_recv_capture
#define CNDI_FRAME_NONE 0
#define CNDI_FRAME_VIDEO 1
#define CNDI_FRAME_AUDIO 2
#define CNDI_FRAME_METADATA 3
#define CNDI_FRAME_ERROR 4
#define CNDI_FRAME_STATUS_CHANGE 100

bool cndi_load(const char* path);
const char* cndi_load_error(void);
bool cndi_initialize(void);
const char* cndi_version(void);

void* cndi_find_create(const NDIlib_find_create_t* settings);
bool cndi_find_wait(void* finder, uint32_t timeout_ms);
const NDIlib_source_t* cndi_find_sources(void* finder, uint32_t* count);
void cndi_find_destroy(void* finder);

void* cndi_recv_create(const NDIlib_recv_create_v3_t* settings);
void cndi_recv_destroy(void* recv);
int cndi_recv_capture(void* recv, NDIlib_video_frame_v2_t* video, NDIlib_audio_frame_v3_t* audio,
                      NDIlib_metadata_frame_t* meta, uint32_t timeout_ms);
void cndi_recv_free_video(void* recv, NDIlib_video_frame_v2_t* video);
void cndi_recv_free_audio(void* recv, NDIlib_audio_frame_v3_t* audio);
void cndi_recv_free_metadata(void* recv, NDIlib_metadata_frame_t* meta);
int cndi_recv_connections(void* recv);
void cndi_recv_performance(void* recv, NDIlib_recv_performance_t* total, NDIlib_recv_performance_t* dropped);

#endif
