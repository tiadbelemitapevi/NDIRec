// Medições do sistema (macOS / Apple Silicon) usadas pelo NDI Rec.
// Tudo com APIs públicas e sem privilégios de administrador.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char name[24];
    uint64_t ibytes;
    uint64_t obytes;
    uint64_t baudrate;   // velocidade do link informada pela placa (bits/s), 0 se desconhecida
    int up;
    int loopback;
} csys_iface;

/// Contadores de bytes (64 bits) de todas as interfaces de rede. Retorna quantas foram escritas.
int csys_net_read(csys_iface *out, int max);

/// Tiques por núcleo lógico (ocupado e total). Retorna o número de núcleos.
int csys_cpu_ticks(uint32_t *busy, uint32_t *total, int max);

/// Tipo de cada núcleo lógico ('E' eficiência / 'P' desempenho), lido do IODeviceTree.
/// Retorna quantos foram identificados (0 = indisponível).
int csys_core_types(char *types, int max);

/// PIDs dos processos filhos (ex.: NDI Record, FFmpeg). Retorna a quantidade.
int csys_child_pids(int ppid, int *out, int max);

/// Tempo de CPU acumulado (unidade bruta do kernel), memória (phys_footprint) e nome do processo.
int csys_proc_usage(int pid, uint64_t *cpu_raw, uint64_t *footprint, char *name, int namelen);

/// Fator para converter tempo absoluto do Mach em nanossegundos.
double csys_abs_to_ns(void);

/// Utilização da GPU em % (mesma fonte do Monitor de Atividade). -1 se indisponível.
double csys_gpu_utilization(void);

/// Estatísticas acumuladas do disco físico que contém `path` (todos os apps).
int csys_disk_io(const char *path,
                 uint64_t *bytes_read, uint64_t *bytes_written,
                 uint64_t *ops_read, uint64_t *ops_written,
                 uint64_t *time_read_ns, uint64_t *time_written_ns,
                 char *bsd, int bsdlen);

/// Memória: apps, wired, comprimida, total (bytes) e nível de pressão (1 normal, 2 atenção, 4 crítica).
int csys_memory(uint64_t *app, uint64_t *wired, uint64_t *compressed, uint64_t *total, int *pressure);

/// Prioridade de disco do processo: 1 = STANDARD (cede a vez para a E/S "importante" de outros apps,
/// como o Logic gravando no mesmo disco), 0 = padrão do macOS. Retorna 0 se aplicou.
int csys_set_disk_yield(int enable);

/// 1 se o Mac está na bateria, 0 na tomada, -1 desconhecido.
int csys_on_battery(void);

#ifdef __cplusplus
}
#endif
