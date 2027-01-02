// Everything the tracer does that differs between Rubies. Each #if has the
// newest Ruby first and the oldest last, so dropping the oldest deletes its
// #else.

#ifndef RIPTIDE_VM_H
#define RIPTIDE_VM_H

#include "vm_core.h"
#include "iseq.h"
#include "ractor_core.h"
#include "yjit.h"
#include "ruby/debug.h"
#include "ruby/version.h"

// Words per instruction, by opcode.
extern const uint8_t rb_vm_insn_len_info[];

// Ruby keeps this one to vm_trace.c.
typedef struct rb_event_hook_struct {
    rb_event_hook_flag_t hook_flags;
    rb_event_flag_t events;
    rb_event_hook_func_t func;
    VALUE data;
    struct rb_event_hook_struct *next;
    struct {
        rb_thread_t *th;
        unsigned int target_line;
    } filter;
} hook_t;

static inline const rb_iseq_t *
frame_iseq(const rb_control_frame_t *cfp)
{
#if RUBY_API_VERSION_CODE >= 40100
    return cfp->_iseq;
#else // Ruby 4.0
    return cfp->iseq;
#endif
}

// How many words of instructions +iseq+ has.
static inline unsigned int
code_size(const rb_iseq_t *iseq)
{
#if RUBY_API_VERSION_CODE >= 40100
    return iseq_body_iseq_size(ISEQ_BODY(iseq));
#else // Ruby 4.0
    return ISEQ_BODY(iseq)->iseq_size;
#endif
}

// The line and events of the instruction at +pc+.
#if RUBY_API_VERSION_CODE >= 40100
static inline struct iseq_insn_info_entry
insn_info_at(const rb_iseq_t *iseq, size_t pc)
{
    return rb_iseq_insn_info_at(iseq, pc);
}
#else // Ruby 4.0, which keeps this lookup to iseq.c
#define IMMEDIATE_TABLE_SIZE 54
struct succ_index_table {
    uint64_t imm_part[IMMEDIATE_TABLE_SIZE / 9];
    struct succ_dict_block {
        unsigned int rank;
        uint64_t small_block_ranks;
        uint64_t bits[512/64];
    } succ_part[FLEX_ARY_LEN];
};

static inline struct iseq_insn_info_entry
insn_info_at(const rb_iseq_t *iseq, size_t pc)
{
    const struct rb_iseq_constant_body *body = ISEQ_BODY(iseq);
    if (body->insns_info.size == 0) return (struct iseq_insn_info_entry){0};
    if (body->insns_info.size == 1) return body->insns_info.body[0];

    const struct succ_index_table *table = body->insns_info.succ_index_table;
    int rank;
    if (pc < IMMEDIATE_TABLE_SIZE) {
        rank = (int)(table->imm_part[pc / 9] >> (pc % 9 * 7)) & 0x7f;
    } else {
        size_t bit = (pc - IMMEDIATE_TABLE_SIZE) % 512;
        const struct succ_dict_block *block = &table->succ_part[(pc - IMMEDIATE_TABLE_SIZE) / 512];
        int before = bit < 64 ? 0 : (int)(block->small_block_ranks >> ((bit / 64 - 1) * 9)) & 0x1ff;
        rank = block->rank + before + __builtin_popcountll(block->bits[bit / 64] << (63 - bit % 64));
    }
    return body->insns_info.body[rank - 1];
}
#endif

// The hook lists of iseqs and methods, by iseq or method.
static inline st_table *
targeted_hooks(void)
{
    rb_ractor_t *ractor = ((rb_thread_t *)RTYPEDDATA_GET_DATA(rb_thread_current()))->ractor;
#if RUBY_API_VERSION_CODE >= 40100
    return &ractor->pub.targeted_hooks;
#else // Ruby 4.0
    return ractor->pub.targeted_hooks;
#endif
}

// The hooks aimed at +iseq+, or NULL.
static inline rb_hook_list_t *
hooks_on(const rb_iseq_t *iseq)
{
    st_data_t list;
    return st_lookup(targeted_hooks(), (st_data_t)iseq, &list) ? (rb_hook_list_t *)list : NULL;
}

// Aims +hook+ at +iseq+ and returns the list it joined, which keeps the iseq
// alive and in place.
static inline const rb_hook_list_t *
add_hook(const rb_iseq_t *iseq, hook_t *hook)
{
    rb_hook_list_t *list = hooks_on(iseq);
    if (!list) {
        list = ZALLOC(rb_hook_list_t);
        list->type = hook_list_type_targeted_iseq;
        st_insert(targeted_hooks(), (st_data_t)iseq, (st_data_t)list);
    }
    hook->next = (hook_t *)list->hooks;
    list->hooks = hook;
    list->events |= hook->events;
    ((rb_iseq_t *)iseq)->aux.exec.local_hooks_cnt++;
    return list;
}

// Compiled code skips a line that was off when it compiled, so traced iseqs
// stay in the interpreter. JITs compile when a count equals their threshold, so
// start far past it.
static inline void
keep_from_jits(const rb_iseq_t *iseq)
{
#if USE_YJIT || USE_ZJIT
#if RUBY_API_VERSION_CODE >= 40100
    // Ruby allocates these on the first call and frees them with the iseq.
    struct rb_iseq_jit_data *jit = iseq->aux.exec.jit_data;
    if (!jit) {
        jit = calloc(1, sizeof(*jit));
        if (!jit) rb_memerror();
        ((rb_iseq_t *)iseq)->aux.exec.jit_data = jit;
    }
    jit->entry_calls = UINT_MAX / 2;
    jit->exception_calls = UINT_MAX / 2;
#else // Ruby 4.0
    struct rb_iseq_constant_body *body = ISEQ_BODY(iseq);
    body->jit_entry_calls = ULONG_MAX / 2;
    body->jit_exception_calls = ULONG_MAX / 2;
#endif
#endif
}

// Whether YJIT compiled +iseq+ from partway in, past the entry that stops it.
static inline int
compiled_midway(const rb_iseq_t *iseq)
{
#if !USE_YJIT
    return 0;
#elif RUBY_API_VERSION_CODE >= 40100
    const struct rb_iseq_jit_data *jit = iseq->aux.exec.jit_data;
    return jit && jit->jit_exception;
#else // Ruby 4.0
    return ISEQ_BODY(iseq)->jit_exception != NULL;
#endif
}

#endif
