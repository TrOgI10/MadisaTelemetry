<script setup lang="ts">
import { computed, ref } from 'vue';
import type { TerminalTelemetry } from '../types/telemetry';
import type { ClientTerminalGroup } from '../utils/clientGrouping';
import { normalizeDelegation } from '../utils/delegations';
import { fixMojibake } from '../utils/telemetryEvaluation';

const MAX_COLLAPSED_TERMINALS = 4;

const props = defineProps<{
  group: ClientTerminalGroup;
}>();

const emit = defineEmits<{
  (e: 'select', terminal: TerminalTelemetry): void;
}>();

const isExpanded = ref(true);
const showAll = ref(false);

const visibleTerminals = computed(() => {
  if (showAll.value || props.group.terminals.length <= MAX_COLLAPSED_TERMINALS) {
    return props.group.terminals;
  }
  return props.group.terminals.slice(0, MAX_COLLAPSED_TERMINALS);
});

const hiddenCount = computed(() => {
  return Math.max(0, props.group.terminals.length - visibleTerminals.value.length);
});

const cardClasses = computed(() => {
  if (props.group.hasOffline || props.group.worstStatus === 'red') {
    return 'border-rose-300 dark:border-rose-900 bg-rose-50/50 dark:bg-rose-950/20';
  }
  if (props.group.worstStatus === 'amber') {
    return 'border-amber-300 dark:border-amber-900 bg-amber-50/40 dark:bg-amber-950/20';
  }
  return 'border-emerald-300 dark:border-emerald-900 bg-emerald-50/40 dark:bg-emerald-950/20';
});

const dividerClasses = computed(() => {
  if (props.group.hasOffline || props.group.worstStatus === 'red') {
    return 'border-rose-200/70 dark:border-rose-900/60';
  }
  if (props.group.worstStatus === 'amber') {
    return 'border-amber-200/70 dark:border-amber-900/60';
  }
  return 'border-emerald-200/70 dark:border-emerald-900/60';
});

const groupDotClasses = computed(() => {
  if (props.group.hasOffline || props.group.worstStatus === 'red') {
    return 'bg-rose-500 animate-pulse';
  }
  if (props.group.worstStatus === 'amber') {
    return 'bg-amber-500';
  }
  return 'bg-emerald-500';
});

const groupStatusLabel = computed(() => {
  if (props.group.hasOffline) return 'Offline';
  if (props.group.worstStatus === 'red') return 'Crítico';
  if (props.group.worstStatus === 'amber') return 'Revisión';
  return 'Óptimo';
});

function getTerminalDotClass(t: TerminalTelemetry): string {
  if (t.isOffline || t.status === 'red') return 'bg-rose-500 animate-pulse';
  if (t.status === 'amber') return 'bg-amber-500';
  return 'bg-emerald-500';
}
</script>

<template>
  <div :class="['rounded-xl border p-4 shadow-sm transition-all flex flex-col gap-3', cardClasses]">
    <!-- Cabecera del grupo -->
    <div
      class="flex items-center justify-between gap-3 cursor-pointer select-none"
      @click="isExpanded = !isExpanded"
    >
      <div class="min-w-0 flex-1">
        <div class="flex items-center gap-2 min-w-0">
          <span class="text-[11px] font-mono font-bold px-2 py-0.5 rounded bg-white/80 dark:bg-slate-800 text-[#1976d2] dark:text-blue-400 border border-slate-200/80 dark:border-slate-700 shrink-0">
            {{ group.terminals.length }} equipos
          </span>
          <span class="text-[11px] text-slate-500 dark:text-slate-400 truncate">
            {{ group.delegations.join(' · ') }}
          </span>
          <span
            v-if="group.hasClockSkew"
            class="inline-flex items-center justify-center w-5 h-5 rounded-md bg-amber-50 dark:bg-amber-950/40 border border-amber-300/80 dark:border-amber-800/70 text-amber-600 dark:text-amber-400 shrink-0"
            title="Al menos un equipo del grupo tiene la hora mal puesta"
            aria-label="Desfase horario en el grupo"
          >
            <svg class="w-3.5 h-3.5" fill="none" stroke="currentColor" viewBox="0 0 24 24" aria-hidden="true">
              <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M12 8v4l3 3m6-3a9 9 0 11-18 0 9 9 0 0118 0z" />
            </svg>
          </span>
        </div>

        <h3 class="font-bold text-slate-900 dark:text-white text-base leading-snug truncate mt-1.5">
          {{ group.displayName }}
        </h3>
      </div>

      <div class="flex items-center gap-2 shrink-0">
        <div class="flex flex-col items-end gap-1">
          <span class="inline-block w-3.5 h-3.5 rounded-full shadow-sm" :class="groupDotClasses" :title="groupStatusLabel"></span>
          <span
            class="text-[10px] font-bold uppercase tracking-wider"
            :class="{
              'text-emerald-700 dark:text-emerald-400': group.worstStatus === 'green' && !group.hasOffline,
              'text-amber-700 dark:text-amber-400': group.worstStatus === 'amber' && !group.hasOffline,
              'text-rose-700 dark:text-rose-400': group.worstStatus === 'red' || group.hasOffline
            }"
          >
            {{ groupStatusLabel }}
          </span>
        </div>

        <button
          type="button"
          :aria-expanded="isExpanded"
          :aria-label="isExpanded ? 'Contraer grupo' : 'Expandir grupo'"
          @click.stop="isExpanded = !isExpanded"
          class="w-7 h-7 inline-flex items-center justify-center rounded-lg bg-white/70 hover:bg-white dark:bg-slate-800/80 dark:hover:bg-slate-700 text-slate-500 dark:text-slate-300 border border-slate-200/80 dark:border-slate-700 transition-colors cursor-pointer"
        >
          <svg
            class="w-3.5 h-3.5 transition-transform"
            :class="isExpanded ? 'rotate-180' : ''"
            fill="none"
            stroke="currentColor"
            viewBox="0 0 24 24"
            aria-hidden="true"
          >
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
          </svg>
        </button>
      </div>
    </div>

    <!-- Lista de equipos dentro del grupo -->
    <div v-if="isExpanded" :class="['pt-2.5 border-t space-y-1.5', dividerClasses]">
      <button
        v-for="t in visibleTerminals"
        :key="t.id || `${t.client_id}_${t.terminal_id}`"
        type="button"
        @click="emit('select', t)"
        class="w-full text-left flex items-center justify-between gap-2 px-2.5 py-1.5 rounded-lg bg-white/75 hover:bg-white dark:bg-slate-900/70 dark:hover:bg-slate-800/90 border border-slate-200/80 dark:border-slate-700/70 transition-colors cursor-pointer focus:outline-none focus:ring-2 focus:ring-[#1976d2]/30"
      >
        <div class="flex items-center gap-2 min-w-0">
          <span class="w-2 h-2 rounded-full shrink-0" :class="getTerminalDotClass(t)"></span>
          <span class="text-[11px] font-mono font-bold text-[#1976d2] dark:text-blue-400 shrink-0">
            {{ t.terminal_id }}
          </span>
          <span class="text-[11px] text-slate-600 dark:text-slate-300 truncate">
            {{ t.client_name }}
          </span>
        </div>

        <div class="flex items-center gap-1.5 shrink-0">
          <span
            v-if="group.delegations.length > 1"
            class="text-[10px] font-semibold text-slate-400 dark:text-slate-500"
          >
            {{ normalizeDelegation(t.delegation) }}
          </span>
          <span
            v-if="t.system?.last_shutdown?.category === 'power_loss'"
            class="text-[10px]"
            :title="fixMojibake(t.system.last_shutdown.label)"
          >
            ⚡
          </span>
          <svg class="w-3.5 h-3.5 text-slate-400" fill="none" stroke="currentColor" viewBox="0 0 24 24" aria-hidden="true">
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M9 5l7 7-7 7" />
          </svg>
        </div>
      </button>

      <button
        v-if="hiddenCount > 0 || (showAll && group.terminals.length > MAX_COLLAPSED_TERMINALS)"
        type="button"
        @click="showAll = !showAll"
        class="w-full text-center py-1 text-[11px] font-semibold text-[#1976d2] dark:text-blue-400 hover:underline cursor-pointer"
      >
        {{ showAll ? 'Mostrar menos' : `Ver ${hiddenCount} equipo${hiddenCount === 1 ? '' : 's'} más` }}
      </button>
    </div>
  </div>
</template>
