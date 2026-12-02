/* SPDX-License-Identifier: MIT */
/*
 * The main stack a program asks for beyond the layer's least
 * (sdk/c/poweros/start.zig): none. A program that wants more defines its
 * own `const size_t __poweros_stack_size`, and this one is not linked.
 */
#include <stddef.h>

const size_t __poweros_stack_size = 0;
