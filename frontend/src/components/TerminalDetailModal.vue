<script setup lang="ts">
import type { TerminalTelemetry } from '../types/telemetry';
import { getDelegationLabel, normalizeDelegation } from '../utils/delegations';
import { formatReportTime, formatShutdownDate } from '../utils/telemetryEvaluation';

defineProps<{
  terminal: TerminalTelemetry | null;
  isAdmin: boolean;
}>();

const emit = defineEmits<{
  (e: 'close'): void;
  (e: 'request-delete', terminal: TerminalTelemetry): void;
}>();
</script>

<template>
  <Teleport to="body">
    <transition
      enter-active-class="transition duration-200 ease-out"
      enter-from-class="opacity-0 scale-95"
      enter-to-class="opacity-100 scale-100"
      leave-active-class="transition duration-150 ease-in"
      leave-from-class="opacity-100 scale-100"
      leave-to-class="opacity-0 scale-95"
    >
      <div
        v-if="terminal"
        class="fixed inset-0 z-50 bg-black/60 backdrop-blur-sm flex items-center justify-center p-4"
        @click.self="emit('close')"
      >
        <div class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl w-full max-w-lg p-6 shadow-2xl relative max-h-[90dvh] overflow-y-auto no-scrollbar">

          <!-- Cabecera del modal -->
          <div class="flex items-start justify-between border-b border-slate-200 dark:border-slate-800 pb-4 gap-3">
            <div>
              <div class="flex items-center gap-2 flex-wrap">
                <span
                  class="w-2.5 h-2.5 rounded-full shrink-0"
                  :class="{
                    'bg-emerald-500': terminal.status === 'green' && !terminal.isOffline,
                    'bg-amber-500': terminal.status === 'amber' && !terminal.isOffline,
                    'bg-rose-500 animate-pulse': terminal.status === 'red' || terminal.isOffline
                  }"
                ></span>
                <h3 class="text-lg font-bold text-slate-900 dark:text-white">{{ terminal.client_id }}</h3>
                <span
                  v-if="terminal.isOffline"
                  class="text-[10px] font-bold px-1.5 py-0.5 rounded bg-rose-100 dark:bg-rose-900/60 text-rose-700 dark:text-rose-300 border border-rose-300 dark:border-rose-700 uppercase animate-pulse"
                >
                  Offline
                </span>
              </div>
              <p class="text-xs text-slate-500 dark:text-slate-400 mt-1">
                {{ terminal.client_name }} ·
                <span :title="getDelegationLabel(terminal.delegation)">{{ normalizeDelegation(terminal.delegation) }}</span>
                · Terminal:
                <span class="font-mono font-bold text-[#1976d2] dark:text-blue-400">{{ terminal.terminal_id }}</span>
              </p>
              <p v-if="terminal.device_id || terminal.id" class="text-[10px] font-mono text-slate-400 mt-0.5">
                ID Equipo: {{ terminal.device_id || terminal.id }}
                <span v-if="terminal.agent_version"> · Agente v{{ terminal.agent_version }}</span>
              </p>
            </div>
            <button
              type="button"
              @click="emit('close')"
              aria-label="Cerrar modal"
              class="w-9 h-9 inline-flex items-center justify-center rounded-xl bg-slate-100 hover:bg-slate-200 dark:bg-slate-800 dark:hover:bg-slate-700 text-slate-500 hover:text-slate-800 dark:text-slate-400 dark:hover:text-white border border-slate-200/70 dark:border-slate-700/70 transition-colors shrink-0 cursor-pointer focus:outline-none focus:ring-2 focus:ring-[#1976d2]/30"
            >
              <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12" />
              </svg>
            </button>
          </div>

          <!-- Aviso Offline -->
          <div
            v-if="terminal.isOffline"
            class="mt-4 p-3 rounded-xl bg-rose-50 dark:bg-rose-950/40 border border-rose-200 dark:border-rose-900/60 text-rose-700 dark:text-rose-300 text-xs flex items-center gap-2"
          >
            <span class="font-bold">⚠️ Sin respuesta:</span> El TPV no emite telemetría desde hace más de 15 minutos (apagado o sin conexion a internet).
          </div>

          <!-- Aviso de desfase horario -->
          <div
            v-if="terminal.hasClockSkew"
            class="mt-3 p-3 rounded-xl bg-amber-50 dark:bg-amber-950/40 border border-amber-300 dark:border-amber-800 text-amber-800 dark:text-amber-300 text-xs flex items-center gap-2"
          >
            <span class="font-bold">🕒</span>
            <span>Este cliente tiene la hora mal puesta</span>
          </div>

          <!-- Último motivo de apagado / reinicio -->
          <div
            v-if="terminal.system?.last_shutdown?.label && terminal.system.last_shutdown.category !== 'unknown'"
            class="mt-3 p-3 rounded-xl border text-xs flex items-start justify-between gap-3"
            :class="terminal.system.last_shutdown.category === 'power_loss'
              ? 'bg-amber-50 dark:bg-amber-950/35 border-amber-300 dark:border-amber-800/70 text-amber-900 dark:text-amber-200'
              : 'bg-slate-50 dark:bg-slate-800/60 border-slate-200 dark:border-slate-700/60 text-slate-700 dark:text-slate-300'"
          >
            <div class="min-w-0">
              <div class="font-semibold flex items-center gap-1.5">
                <span>{{ terminal.system.last_shutdown.category === 'power_loss' ? '⚡' : '🔄' }}</span>
                <span>Último apagado/reinicio: {{ terminal.system.last_shutdown.label }}</span>
              </div>
              <p v-if="terminal.system.last_shutdown.detail" class="text-[11px] opacity-80 mt-0.5">
                {{ terminal.system.last_shutdown.detail }}
              </p>
            </div>
            <span
              v-if="terminal.system.last_shutdown.occurred_at"
              class="font-mono text-[10px] opacity-75 shrink-0"
            >
              {{ formatShutdownDate(terminal.system.last_shutdown.occurred_at) }}
            </span>
          </div>

          <!-- Métricas de Hardware y Servicio -->
          <div class="mt-4 grid grid-cols-2 gap-2.5 text-xs">
            <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
              <span class="text-[10px] text-slate-400 uppercase font-semibold block">CPU</span>
              <span class="font-mono text-base font-bold text-slate-800 dark:text-white">
                {{ terminal.system.cpu_usage_percent }}%
              </span>
            </div>

            <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
              <span class="text-[10px] text-slate-400 uppercase font-semibold block">RAM</span>
              <span class="font-mono text-base font-bold text-slate-800 dark:text-white">
                {{ terminal.system.ram_usage_percent ?? (terminal.system.ram_total_gb ? Math.round((terminal.system.ram_used_gb / terminal.system.ram_total_gb) * 100) : 0) }}%
              </span>
              <span class="text-[11px] text-slate-400 block truncate">
                {{ terminal.system.ram_used_gb }}/{{ terminal.system.ram_total_gb }} GB
              </span>
            </div>

            <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
              <span class="text-[10px] text-slate-400 uppercase font-semibold block">Disco C: Libre</span>
              <span class="font-mono text-base font-bold text-slate-800 dark:text-white">
                {{ terminal.system.disk_c_percent_free }}%
              </span>
              <span class="text-[11px] text-slate-400 block truncate">
                {{ terminal.system.disk_c_free_gb !== undefined ? `${terminal.system.disk_c_free_gb} GB` : 'N/A' }}
              </span>
            </div>

            <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
              <span class="text-[10px] text-slate-400 uppercase font-semibold block">SQL Server</span>
              <span
                :class="[
                  'font-mono text-base font-bold',
                  terminal.system.sql_service_status === 'Running'
                    ? 'text-emerald-600 dark:text-emerald-400'
                    : 'text-rose-600 dark:text-rose-400'
                ]"
              >
                {{ terminal.system.sql_service_status }}
              </span>
            </div>
          </div>

          <!-- Estado de actividad y hora del último reporte -->
          <div class="mt-3 bg-slate-50 dark:bg-slate-800/40 px-3.5 py-2.5 rounded-xl border border-slate-200/70 dark:border-slate-700/60 flex items-center justify-between text-xs text-slate-500 dark:text-slate-400">
            <div class="flex items-center gap-1.5">
              <span
                class="inline-block w-2 h-2 rounded-full"
                :class="{
                  'bg-emerald-500': terminal.status === 'green' && !terminal.isOffline,
                  'bg-amber-500': terminal.status === 'amber' && !terminal.isOffline,
                  'bg-rose-500 animate-pulse': terminal.status === 'red' || terminal.isOffline
                }"
              ></span>
              <span>Activo:</span>
              <strong class="font-mono text-slate-700 dark:text-slate-200">
                {{ terminal.system.uptime_human || terminal.system.uptime_formatted || 'Desconocido' }}
              </strong>
            </div>
            <span>
              Último reporte:
              <strong class="font-mono text-slate-700 dark:text-slate-200">
                {{ formatReportTime(terminal.timestamp ?? terminal.last_seen) }}
              </strong>
            </span>
          </div>

          <!-- Red: IP Privada y Pública lado a lado -->
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-3 my-4">
            <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200 dark:border-slate-700/60">
              <div class="text-[11px] text-slate-500 dark:text-slate-400 font-medium mb-1 flex items-center gap-1.5">
                <span class="w-2 h-2 rounded-full bg-[#1976d2]"></span>
                IP Privada (Local)
              </div>
              <div class="font-mono text-sm text-slate-800 dark:text-slate-200 font-semibold">
                {{ terminal.system.ip_private || 'No disponible' }}
              </div>
            </div>

            <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200 dark:border-slate-700/60">
              <div class="text-[11px] text-slate-500 dark:text-slate-400 font-medium mb-1 flex items-center gap-1.5">
                <span class="w-2 h-2 rounded-full bg-emerald-500"></span>
                IP Pública (Router / WAN)
              </div>
              <div class="font-mono text-sm text-[#1976d2] dark:text-blue-400 font-semibold">
                {{ terminal.system.ip_public || 'No disponible' }}
              </div>
            </div>
          </div>

          <!-- Top 3 Procesos por RAM -->
          <div class="mt-4">
            <h4 class="text-xs uppercase tracking-wider text-slate-500 dark:text-slate-400 font-semibold mb-2">
              Top 3 Procesos (Consumo RAM)
            </h4>
            <div class="space-y-1.5">
              <div
                v-for="(proc, index) in terminal.system.top_ram_processes || []"
                :key="'ram_' + index"
                class="flex items-center justify-between text-xs bg-slate-50 dark:bg-slate-950/60 px-3 py-2 rounded-lg border border-slate-200 dark:border-slate-800"
              >
                <span class="font-mono text-slate-700 dark:text-slate-300">{{ proc.name }}</span>
                <span class="text-[#1976d2] dark:text-blue-400 font-semibold">{{ proc.ram_mb }} MB</span>
              </div>
              <p v-if="!terminal.system.top_ram_processes?.length" class="text-xs text-slate-400 italic">
                Sin datos de procesos en este reporte.
              </p>
            </div>
          </div>

          <!-- Top 3 Procesos por CPU -->
          <div class="mt-4">
            <h4 class="text-xs uppercase tracking-wider text-slate-500 dark:text-slate-400 font-semibold mb-2">
              Top 3 Procesos (Carga CPU acumulada)
            </h4>
            <div class="space-y-1.5">
              <div
                v-for="(proc, index) in terminal.system.top_cpu_processes || []"
                :key="'cpu_' + index"
                class="flex items-center justify-between text-xs bg-slate-50 dark:bg-slate-950/60 px-3 py-2 rounded-lg border border-slate-200 dark:border-slate-800"
              >
                <span class="font-mono text-slate-700 dark:text-slate-300">{{ proc.name }}</span>
                <span class="text-amber-600 dark:text-amber-400 font-semibold">{{ proc.cpu_seconds }} s</span>
              </div>
              <p v-if="!terminal.system.top_cpu_processes?.length" class="text-xs text-slate-400 italic">
                Sin datos de procesos en este reporte.
              </p>
            </div>
          </div>

          <!-- Historial de cambios registrados en el documento -->
          <div v-if="terminal.last_changes?.length" class="mt-4">
            <h4 class="text-xs uppercase tracking-wider text-slate-500 dark:text-slate-400 font-semibold mb-2">
              Últimos cambios del equipo
            </h4>
            <div class="space-y-1.5">
              <div
                v-for="(chg, idx) in terminal.last_changes.slice(0, 5)"
                :key="idx"
                class="flex items-center justify-between gap-2 text-xs bg-slate-50 dark:bg-slate-950/60 px-3 py-2 rounded-lg border border-slate-200 dark:border-slate-800"
              >
                <span class="text-slate-700 dark:text-slate-300 truncate">{{ chg.summary }}</span>
                <span class="text-[10px] font-mono text-slate-400 shrink-0">
                  {{ formatShutdownDate(chg.timestamp) }}
                </span>
              </div>
            </div>
          </div>

          <!-- Pie del modal -->
          <div class="mt-6 pt-4 border-t border-slate-200 dark:border-slate-800 flex items-center justify-between gap-3">
            <button
              v-if="isAdmin"
              type="button"
              @click="emit('request-delete', terminal)"
              class="px-3.5 py-2 bg-rose-50 hover:bg-rose-100 dark:bg-rose-950/40 dark:hover:bg-rose-950/70 text-rose-700 dark:text-rose-300 border border-rose-200 dark:border-rose-800 rounded-lg text-xs font-semibold transition-colors cursor-pointer"
            >
              Eliminar equipo
            </button>
            <div v-else></div>
            <button
              type="button"
              @click="emit('close')"
              class="px-4 py-2 bg-slate-100 hover:bg-slate-200 dark:bg-slate-800 dark:hover:bg-slate-700 text-slate-700 dark:text-slate-200 rounded-lg text-xs font-semibold transition-colors cursor-pointer"
            >
              Cerrar
            </button>
          </div>
        </div>
      </div>
    </transition>
  </Teleport>
</template>
