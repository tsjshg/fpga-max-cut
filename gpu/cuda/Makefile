# CUDA 版（NVIDIA の GPU、DGX Spark の GB10 で確かめた）。nvcc が PATH に無ければ /usr/local/cuda/bin/nvcc
NVCC ?= $(shell command -v nvcc || echo /usr/local/cuda/bin/nvcc)
ARCH ?= native
NVFLAGS ?= -O3 -std=c++17 -arch=$(ARCH) -lineinfo

sa_cuda: sa_cuda.cu
	$(NVCC) $(NVFLAGS) -o $@ $<

clean:
	rm -f sa_cuda
