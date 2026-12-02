#ifndef BFS_GPU_H
#define BFS_GPU_H

#include "bfs_cpu.h"

// variant: 1 - gpu1 (atomiki), 2 - gpu2 (bez atomików)
int bfs_gpu(const Graph *g, uint32_t source, uint32_t target, int variant, Path *path);

#endif
