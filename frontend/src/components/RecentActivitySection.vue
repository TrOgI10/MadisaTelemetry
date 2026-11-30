<script setup lang="ts">
import { computed } from 'vue';
import type { ChangeLogEntry, RecentReportEntry, TerminalTelemetry } from '../types/telemetry';
import { RECENT_LIMIT_OPTIONS, type RecentLimit } from '../utils/recentActivity';
import { getDelegationLabel, normalizeDelegation } from '../utils/delegations';
import { fixMojibake, formatRelativeTime, formatReportDateTime } from '../utils/telemetryEvaluation';

const props = defineProps<{
  entries: RecentReportEntry[];
  limit: RecentLimit;
  totalAvailable: number;
  selectedDelegation: string;
}>();

const emit = defineEmits<{
  (e: 'update:limit', value: RecentLimit): void;
  (e: 'select', terminal: TerminalTelemetry): void;
}>();

const headerSubtitle = computed(() => {
  const scope = props.selectedDelegation === 'TODAS' ? 'todas las delegaciones' : `delegación ${props.selectedDelegation}`;
  return `Mostrando ${props.entries.length} de ${props.totalAvailable} en ${scope}`;
});

function isInternalChange(chg: ChangeLogEntry): boolean {
  if (chg.field === 'client_name' || chg.field === 'delegation') return true;
  const cleanSummary = fixMojibake(chg.summary).trim().toLowerCase();
  return cleanSummary.startsWith('nombre interno:') || cleanSummary.startsWith('delegación:') || cleanSummary.startsWith('delegacion:');
}

function getVisibleChanges(changes: ChangeLogEntry[]): ChangeLogEntry[] {
  return changes.filter((chg) => !isInternalChange(chg));
}

function getStatusText(t: TerminalTelemetry): string {
  if (t.isOffline) return 'Offline';
  if (t.status === 'red') return 'Crítico';
  if (t.status === 'amber') return 'Revisión';
  return 'Óptimo';
}

function getStatusBadgeClasses(t: TerminalTelemetry): string {
  if (t.isOffline || t.status === 'red') {
    return 'bg-rose-100 dark:bg-rose-950/60 text-rose-700 dark:text-rose-300 border-rose-200 dark:border-rose-800';
  }
  if (t.status === 'amber') {
    return 'bg-amber-100 dark:bg-amber-950/60 text-amber-700 dark:text-amber-300 border-amber-200 dark:border-amber-800';
  }
  return 'bg-emerald-100 dark:bg-emerald-950/60 text-emerald-700 dark:text-emerald-300 border-emerald-200 dark:border-emerald-800';
}

function getDotClasses(t: TerminalTelemetry): string {
  if (t.isOffline || t.status === 'red') return 'bg-rose-500 animate-pulse';
  if (t.status === 'amber') return 'bg-amber-500';
  return 'bg-emerald-500';
}
</script>

<template>
  <section class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl shadow-sm overflow-hidden">
    <!-- Cabecera y selector 10 / 25 / 50 -->
    <div class="px-5 py-4 border-b border-slate-200 dark:border-slate-800 flex flex-col sm:flex-row sm:items-center justify-between gap-3 bg-slate-50/70 dark:bg-slate-900/60">
      <div>
        <h2 class="text-sm font-bold text-slate-900 dark:text-white flex items-center gap-2">
          <span class="w-2 h-2 rounded-full bg-[#1976d2]"></span>
          Últimos Registros y Cambios
        </h2>
        <p class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
          {{ headerSubtitle }} · Ordenados por recepción más reciente
        </p>
      </div>

      <div class="flex items-center gap-1.5 self-start sm:self-auto" role="group" aria-label="Cantidad de registros recientes">
        <span class="text-[11px] text-slate-500 dark:text-slate-400 font-medium mr-1">Mostrar:</span>
        <button
          v-for="opt in RECENT_LIMIT_OPTIONS"
          :key="opt"
          type="button"
          @click="emit('update:limit', opt)"
          :aria-pressed="limit === opt"
          :class="[
            'px-2.5 py-1 rounded-lg text-xs font-bold transition-colors border cursor-pointer',
            limit === opt
              ? 'bg-[#1976d2] text-white border-[#1976d2] shadow-sm'
              : 'bg-white dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700 hover:bg-slate-100 dark:hover:bg-slate-700'
          ]"
        >
          {{ opt }}
        </button>
      </div>
    </div>

    <!-- Lista vacía -->
    <div v-if="entries.length === 0" class="py-12 px-4 text-center text-xs text-slate-400 dark:text-slate-500">
      No hay registros recientes disponibles para los filtros actuales.
    </div>

    <!-- Filas de registros recientes -->
    <div v-else class="divide-y divide-slate-100 dark:divide-slate-800/80">
      <button
        v-for="entry in entries"
        :key="entry.terminal.id || `${entry.terminal.client_id}_${entry.terminal.terminal_id}`"
        type="button"
        @click="emit('select', entry.terminal)"
        class="w-full text-left px-4 sm:px-5 py-3.5 hover:bg-slate-50 dark:hover:bg-slate-800/40 transition-colors flex flex-col gap-2 cursor-pointer focus:outline-none focus:bg-blue-50/40 dark:focus:bg-slate-800/60"
      >
        <div class="flex flex-col sm:flex-row sm:items-center justify-between gap-2">
          <!-- Identidad y estado -->
          <div class="flex items-center gap-2.5 min-w-0 flex-wrap">
            <span class="w-2.5 h-2.5 rounded-full shrink-0" :class="getDotClasses(entry.terminal)"></span>
            <span class="font-bold text-sm text-slate-900 dark:text-white truncate">
              {{ entry.terminal.client_id }}
            </span>
            <span class="text-xs text-slate-500 dark:text-slate-400 truncate max-w-[190px]">
              {{ entry.terminal.client_name }}
            </span>
            <span class="text-[11px] font-mono font-bold px-2 py-0.5 rounded bg-slate-100 dark:bg-slate-800 text-[#1976d2] dark:text-blue-400 border border-slate-200 dark:border-slate-700">
              {{ entry.terminal.terminal_id }}
            </span>
            <span
              class="text-[10px] font-bold px-1.5 py-0.5 rounded bg-blue-50 dark:bg-blue-950/60 text-[#1976d2] dark:text-blue-300 border border-blue-200/70 dark:border-blue-800/60"
              :title="getDelegationLabel(entry.terminal.delegation)"
            >
              {{ normalizeDelegation(entry.terminal.delegation) }}
            </span>
          </div>

          <!-- Semáforo + Timestamp -->
          <div class="flex items-center gap-2.5 shrink-0 self-start sm:self-auto">
            <span
              class="text-[10px] font-bold uppercase tracking-wider px-2 py-0.5 rounded border"
              :class="getStatusBadgeClasses(entry.terminal)"
            >
              {{ getStatusText(entry.terminal) }}
            </span>
            <div class="text-right">
              <div class="text-xs font-semibold text-slate-700 dark:text-slate-200">
                {{ formatRelativeTime(entry.reportMs ?? entry.terminal.timestamp ?? entry.terminal.last_seen) }}
              </div>
              <div class="text-[10px] font-mono text-slate-400">
                {{ formatReportDateTime(entry.reportMs ?? entry.terminal.timestamp ?? entry.terminal.last_seen) }}
              </div>
            </div>
          </div>
        </div>

        <!-- Métricas clave y lista de cambios / alertas -->
        <div class="flex flex-wrap items-center justify-between gap-2 text-[11px]">
          <div class="flex flex-wrap items-center gap-3 text-slate-500 dark:text-slate-400 font-mono">
            <span>CPU <strong class="text-slate-700 dark:text-slate-200">{{ entry.terminal.system?.cpu_usage_percent ?? 0 }}%</strong></span>
            <span>
              RAM
              <strong class="text-slate-700 dark:text-slate-200">
                {{ entry.terminal.system?.ram_usage_percent ?? 0 }}%
              </strong>
            </span>
            <span>
              C: Libre
              <strong
                :class="(entry.terminal.system?.disk_c_percent_free ?? 100) <= 15 ? 'text-amber-600 dark:text-amber-400' : 'text-slate-700 dark:text-slate-200'"
              >
                {{ entry.terminal.system?.disk_c_percent_free ?? 0 }}%
              </strong>
            </span>
            <span>
              SQL:
              <strong
                :class="entry.terminal.system?.sql_service_status === 'Running' ? 'text-emerald-600 dark:text-emerald-400' : 'text-slate-600 dark:text-slate-300'"
              >
                {{ entry.terminal.system?.sql_service_status || 'N/A' }}
              </strong>
            </span>
          </div>

          <!-- Badges de cambios detectados y alertas -->
          <div class="flex flex-wrap items-center gap-1.5">
            <span
              v-if="entry.terminal.hasClockSkew"
              class="text-[10px] font-semibold px-2 py-0.5 rounded bg-amber-50 dark:bg-amber-950/50 text-amber-700 dark:text-amber-300 border border-amber-200 dark:border-amber-800"
            >
              🕒 Desfase horario
            </span>
            <span
              v-if="entry.terminal.system?.last_shutdown?.category === 'power_loss'"
              class="text-[10px] font-semibold px-2 py-0.5 rounded bg-amber-50 dark:bg-amber-950/50 text-amber-800 dark:text-amber-300 border border-amber-200 dark:border-amber-800"
            >
              ⚡ {{ fixMojibake(entry.terminal.system.last_shutdown.label) }}
            </span>
            <span
              v-for="(chg, idx) in getVisibleChanges(entry.changes)"
              :key="idx"
              class="text-[10px] font-medium px-2 py-0.5 rounded bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-300 border border-slate-200 dark:border-slate-700"
              :title="chg.timestamp"
            >
              {{ fixMojibake(chg.summary) }}
            </span>
            <span
              v-if="getVisibleChanges(entry.changes).length === 0 && !entry.terminal.hasClockSkew && entry.terminal.system?.last_shutdown?.category !== 'power_loss'"
              class="text-[10px] text-slate-400 dark:text-slate-500 italic"
            >
              Sin cambios recientes
            </span>
          </div>
        </div>
      </button>
    </div>
  </section>
</template>
