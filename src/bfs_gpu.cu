#include "common.h"
#include "bfs_gpu.h"
#include <cuda_runtime.h>

#define BLOCK 256   // wątków w bloku
#define CAP 4096    // pojemność bufora bloku w pamięci shared (16 KB)

#define CUDA_CHECK(call)                                                        \
    do {                                                                        \
        cudaError_t err_ = (call);                                              \
        if (err_ != cudaSuccess) {                                              \
            printf("CUDA error: %s\n  in %s (%s:%d)\n", cudaGetErrorString(err_), \
                   #call, __FILE__, __LINE__);                                  \
            exit(1);                                                            \
        }                                                                       \
    } while (0)

// Czas operacji na GPU mierzony zdarzeniami CUDA (cudaEventRecord / cudaEventElapsedTime).
// Te same operacje powtarzają się na każdym poziomie BFS, więc czasy są sumowane.
typedef struct {
    cudaEvent_t start, stop;
    double total;   // sekundy
} GpuTimer;

static void timer_create(GpuTimer *t)
{
    CUDA_CHECK(cudaEventCreate(&t->start));
    CUDA_CHECK(cudaEventCreate(&t->stop));
    t->total = 0.0;
}

static void timer_start(GpuTimer *t)
{
    CUDA_CHECK(cudaEventRecord(t->start));
}

static void timer_stop(GpuTimer *t)
{
    CUDA_CHECK(cudaEventRecord(t->stop));
    CUDA_CHECK(cudaEventSynchronize(t->stop));
    float ms = 0.0f;
    CUDA_CHECK(cudaEventElapsedTime(&ms, t->start, t->stop));
    t->total += ms / 1000.0;
}

static void timer_destroy(GpuTimer *t)
{
    CUDA_CHECK(cudaEventDestroy(t->start));
    CUDA_CHECK(cudaEventDestroy(t->stop));
}

// Suma prefiksowa włączna w bloku (Hillis-Steele). Muszą ją wywołać wszystkie wątki bloku.
__device__ uint32_t block_inclusive_scan(uint32_t *s, uint32_t value)
{
    uint32_t tid = threadIdx.x;
    s[tid] = value;
    __syncthreads();
    for (uint32_t k = 1; k < blockDim.x; k *= 2) {
        uint32_t x = (tid >= k) ? s[tid - k] : 0;
        __syncthreads();
        s[tid] += x;
        __syncthreads();
    }
    return s[tid];
}

// ---------------------------------------------------------------- gpu1

__global__ void gpu1_level(const uint32_t *row_offsets, const uint32_t *col_indices,
                           const uint32_t *frontier, uint32_t frontier_size,
                           uint32_t *parent, uint32_t *next, uint32_t *next_count,
                           uint32_t target, uint32_t *found)
{
    __shared__ uint32_t buf[CAP];
    __shared__ uint32_t block_count;
    __shared__ uint32_t base;

    if (threadIdx.x == 0)
        block_count = 0;
    __syncthreads();

    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < frontier_size) {
        uint32_t u = frontier[i];
        for (uint32_t e = row_offsets[u]; e < row_offsets[u + 1]; e++) {
            uint32_t v = col_indices[e];
            if (atomicCAS(&parent[v], NO_VERTEX, u) == NO_VERTEX) {
                if (v == target)
                    *found = 1;
                uint32_t pos = atomicAdd(&block_count, 1u);
                if (pos < CAP)
                    buf[pos] = v;
                else
                    next[atomicAdd(next_count, 1u)] = v;   // bufor pełny
            }
        }
    }
    __syncthreads();

    uint32_t count = min(block_count, (uint32_t)CAP);
    if (threadIdx.x == 0)
        base = atomicAdd(next_count, count);
    __syncthreads();

    for (uint32_t j = threadIdx.x; j < count; j += blockDim.x)
        next[base + j] = buf[j];
}

// ---------------------------------------------------------------- gpu2
// parent_edge[v] - numer łuku (indeks w col_indices), którego zapis do v "wygrał" w kernelu A.
// Łuk jest unikalny, więc v trafia do next dokładnie raz, nawet gdy ta sama
// krawędź występuje w pliku kilka razy.

__global__ void gpu2_set_parent(const uint32_t *row_offsets, const uint32_t *col_indices,
                                const uint32_t *frontier, uint32_t frontier_size,
                                uint32_t *parent, uint32_t *parent_edge,
                                uint32_t target, uint32_t *found)
{
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= frontier_size)
        return;
    uint32_t u = frontier[i];
    for (uint32_t e = row_offsets[u]; e < row_offsets[u + 1]; e++) {
        uint32_t v = col_indices[e];
        if (parent[v] == NO_VERTEX) {
            parent[v] = u;
            parent_edge[v] = e;
            if (v == target)
                *found = 1;
        }
    }
}

__global__ void gpu2_count(const uint32_t *row_offsets, const uint32_t *col_indices,
                           const uint32_t *frontier, uint32_t frontier_size,
                           const uint32_t *parent_edge, uint32_t *offset_in_block, uint32_t *block_sum)
{
    __shared__ uint32_t s[BLOCK];

    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    uint32_t cnt = 0;
    if (i < frontier_size) {
        uint32_t u = frontier[i];
        for (uint32_t e = row_offsets[u]; e < row_offsets[u + 1]; e++)
            if (parent_edge[col_indices[e]] == e)
                cnt++;
    }

    uint32_t incl = block_inclusive_scan(s, cnt);
    if (i < frontier_size)
        offset_in_block[i] = incl - cnt;
    if (threadIdx.x == blockDim.x - 1)
        block_sum[blockIdx.x] = incl;
}

// Uruchamiany jako jeden blok; tablica block_sum jest przetwarzana kawałkami po BLOK.
__global__ void gpu2_scan_blocks(const uint32_t *block_sum, uint32_t num_blocks,
                                 uint32_t *block_offset, uint32_t *next_count)
{
    __shared__ uint32_t s[BLOCK];

    uint32_t carry = 0;
    for (uint32_t j = 0; j < num_blocks; j += blockDim.x) {
        uint32_t idx = j + threadIdx.x;
        uint32_t val = (idx < num_blocks) ? block_sum[idx] : 0;
        uint32_t incl = block_inclusive_scan(s, val);
        if (idx < num_blocks)
            block_offset[idx] = incl - val + carry;
        carry += s[blockDim.x - 1];
        __syncthreads();
    }
    if (threadIdx.x == 0)
        *next_count = carry;
}

__global__ void gpu2_write(const uint32_t *row_offsets, const uint32_t *col_indices,
                           const uint32_t *frontier, uint32_t frontier_size,
                           const uint32_t *parent_edge, const uint32_t *offset_in_block,
                           const uint32_t *block_sum, const uint32_t *block_offset,
                           uint32_t *next)
{
    __shared__ uint32_t buf[CAP];

    uint32_t count = block_sum[blockIdx.x];
    uint32_t base = block_offset[blockIdx.x];
    bool use_buf = (count <= CAP);

    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < frontier_size) {
        uint32_t u = frontier[i];
        uint32_t pos = offset_in_block[i];
        for (uint32_t e = row_offsets[u]; e < row_offsets[u + 1]; e++) {
            uint32_t v = col_indices[e];
            if (parent_edge[v] == e) {
                if (use_buf)
                    buf[pos] = v;
                else
                    next[base + pos] = v;   // bufor za mały
                pos++;
            }
        }
    }
    __syncthreads();

    if (use_buf)
        for (uint32_t j = threadIdx.x; j < count; j += blockDim.x)
            next[base + j] = buf[j];
}

// ---------------------------------------------------------------- host

int bfs_gpu(const Graph *g, uint32_t source, uint32_t target, int variant, Path *path)
{
    path->vertices = NULL;
    path->length = 0;

    uint32_t n = g->num_vertices;
    size_t vbytes = (size_t)n * sizeof(uint32_t);
    size_t max_blocks = ((size_t)n + BLOCK - 1) / BLOCK;

    // Pierwsze wywołanie CUDA tworzy kontekst - to stały koszt startu, mierzony osobno.
    double t0 = now_seconds();
    CUDA_CHECK(cudaFree(0));
    double t_init = now_seconds() - t0;

    t0 = now_seconds();
    uint32_t *d_row, *d_col, *d_parent, *d_frontier, *d_next, *d_counters;
    uint32_t *d_parent_edge = NULL, *d_offset_in_block = NULL, *d_block_sum = NULL, *d_block_offset = NULL;
    CUDA_CHECK(cudaMalloc(&d_row, ((size_t)n + 1) * sizeof(uint32_t)));
    CUDA_CHECK(cudaMalloc(&d_col, ((size_t)g->num_arcs + 1) * sizeof(uint32_t)));
    CUDA_CHECK(cudaMalloc(&d_parent, vbytes));
    CUDA_CHECK(cudaMalloc(&d_frontier, vbytes));
    CUDA_CHECK(cudaMalloc(&d_next, vbytes));
    CUDA_CHECK(cudaMalloc(&d_counters, 2 * sizeof(uint32_t)));   // [0] next_count, [1] found
    if (variant == 2) {
        CUDA_CHECK(cudaMalloc(&d_parent_edge, vbytes));
        CUDA_CHECK(cudaMalloc(&d_offset_in_block, vbytes));
        CUDA_CHECK(cudaMalloc(&d_block_sum, max_blocks * sizeof(uint32_t)));
        CUDA_CHECK(cudaMalloc(&d_block_offset, max_blocks * sizeof(uint32_t)));
    }
    double t_alloc = now_seconds() - t0;

    GpuTimer t_copy_graph, t_setup, t_counters, t_copy_parent;
    GpuTimer t_k1, t_kA, t_kB, t_kC, t_kD;
    timer_create(&t_copy_graph);
    timer_create(&t_setup);
    timer_create(&t_counters);
    timer_create(&t_copy_parent);
    timer_create(&t_k1);
    timer_create(&t_kA);
    timer_create(&t_kB);
    timer_create(&t_kC);
    timer_create(&t_kD);

    timer_start(&t_copy_graph);
    CUDA_CHECK(cudaMemcpy(d_row, g->row_offsets, ((size_t)n + 1) * sizeof(uint32_t), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(d_col, g->col_indices, (size_t)g->num_arcs * sizeof(uint32_t), cudaMemcpyHostToDevice));
    timer_stop(&t_copy_graph);

    timer_start(&t_setup);
    CUDA_CHECK(cudaMemset(d_parent, 0xFF, vbytes));   // wszystkie bajty 0xFF = NO_VERTEX
    if (variant == 2)
        CUDA_CHECK(cudaMemset(d_parent_edge, 0xFF, vbytes));
    CUDA_CHECK(cudaMemcpy(d_parent + source, &source, sizeof(uint32_t), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(d_frontier, &source, sizeof(uint32_t), cudaMemcpyHostToDevice));
    timer_stop(&t_setup);

    uint32_t frontier_size = 1;
    uint32_t counters[2] = {0, (uint32_t)(source == target)};
    uint32_t levels = 0;

    while (frontier_size > 0 && !counters[1]) {
        uint32_t blocks = (frontier_size + BLOCK - 1) / BLOCK;

        timer_start(&t_counters);
        CUDA_CHECK(cudaMemset(d_counters, 0, 2 * sizeof(uint32_t)));
        timer_stop(&t_counters);

        if (variant == 1) {
            timer_start(&t_k1);
            gpu1_level<<<blocks, BLOCK>>>(d_row, d_col, d_frontier, frontier_size, d_parent,
                                          d_next, &d_counters[0], target, &d_counters[1]);
            CUDA_CHECK(cudaGetLastError());
            timer_stop(&t_k1);
        } else {
            timer_start(&t_kA);
            gpu2_set_parent<<<blocks, BLOCK>>>(d_row, d_col, d_frontier, frontier_size,
                                               d_parent, d_parent_edge, target, &d_counters[1]);
            CUDA_CHECK(cudaGetLastError());
            timer_stop(&t_kA);

            timer_start(&t_kB);
            gpu2_count<<<blocks, BLOCK>>>(d_row, d_col, d_frontier, frontier_size,
                                          d_parent_edge, d_offset_in_block, d_block_sum);
            CUDA_CHECK(cudaGetLastError());
            timer_stop(&t_kB);

            timer_start(&t_kC);
            gpu2_scan_blocks<<<1, BLOCK>>>(d_block_sum, blocks, d_block_offset, &d_counters[0]);
            CUDA_CHECK(cudaGetLastError());
            timer_stop(&t_kC);

            timer_start(&t_kD);
            gpu2_write<<<blocks, BLOCK>>>(d_row, d_col, d_frontier, frontier_size, d_parent_edge,
                                          d_offset_in_block, d_block_sum, d_block_offset, d_next);
            CUDA_CHECK(cudaGetLastError());
            timer_stop(&t_kD);
        }

        timer_start(&t_counters);
        CUDA_CHECK(cudaMemcpy(counters, d_counters, 2 * sizeof(uint32_t), cudaMemcpyDeviceToHost));
        timer_stop(&t_counters);

        uint32_t *tmp = d_frontier;
        d_frontier = d_next;
        d_next = tmp;
        frontier_size = counters[0];
        levels++;
    }

    int status = 0;
    uint32_t *parent = (uint32_t *)malloc(vbytes ? vbytes : 1);
    if (!parent) {
        printf("Error: out of memory (GPU BFS parent copy)\n");
        status = -1;
    } else {
        timer_start(&t_copy_parent);
        CUDA_CHECK(cudaMemcpy(parent, d_parent, vbytes, cudaMemcpyDeviceToHost));
        timer_stop(&t_copy_parent);
    }

    t0 = now_seconds();
    if (status == 0)
        status = build_path_from_parents(parent, source, target, path);
    double t_path = now_seconds() - t0;
    free(parent);

    printf("  [gpu]  BFS levels:             %10u\n", levels);
    printf("  [time] CUDA init (context):    %10.4f s\n", t_init);
    printf("  [time] GPU memory allocation:  %10.4f s\n", t_alloc);
    printf("  [time] copy graph CPU->GPU:    %10.4f s\n", t_copy_graph.total);
    printf("  [time] init parent/frontier:   %10.4f s\n", t_setup.total);
    if (variant == 1) {
        printf("  [time] kernel gpu1 (all lvls): %10.4f s\n", t_k1.total);
    } else {
        printf("  [time] kernel A (parent):      %10.4f s\n", t_kA.total);
        printf("  [time] kernel B (count+scan):  %10.4f s\n", t_kB.total);
        printf("  [time] kernel C (block scan):  %10.4f s\n", t_kC.total);
        printf("  [time] kernel D (write next):  %10.4f s\n", t_kD.total);
    }
    printf("  [time] level counters GPU<->CPU:%9.4f s\n", t_counters.total);
    printf("  [time] copy parent GPU->CPU:   %10.4f s\n", t_copy_parent.total);
    printf("  [time] path from parent (CPU): %10.4f s\n", t_path);

    timer_destroy(&t_copy_graph);
    timer_destroy(&t_setup);
    timer_destroy(&t_counters);
    timer_destroy(&t_copy_parent);
    timer_destroy(&t_k1);
    timer_destroy(&t_kA);
    timer_destroy(&t_kB);
    timer_destroy(&t_kC);
    timer_destroy(&t_kD);

    CUDA_CHECK(cudaFree(d_row));
    CUDA_CHECK(cudaFree(d_col));
    CUDA_CHECK(cudaFree(d_parent));
    CUDA_CHECK(cudaFree(d_frontier));
    CUDA_CHECK(cudaFree(d_next));
    CUDA_CHECK(cudaFree(d_counters));
    CUDA_CHECK(cudaFree(d_parent_edge));
    CUDA_CHECK(cudaFree(d_offset_in_block));
    CUDA_CHECK(cudaFree(d_block_sum));
    CUDA_CHECK(cudaFree(d_block_offset));
    return status;
}
