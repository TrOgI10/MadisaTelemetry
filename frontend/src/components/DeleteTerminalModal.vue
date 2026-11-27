<script setup lang="ts">
import { ref, watch } from 'vue';
import type { TerminalTelemetry } from '../types/telemetry';
import { normalizeDelegation } from '../utils/delegations';

const props = defineProps<{
  terminal: TerminalTelemetry | null;
  consolidateInto?: TerminalTelemetry | null;
  isAdmin: boolean;
  deleting: boolean;
  errorMsg: string;
}>();

const emit = defineEmits<{
  (e: 'cancel'): void;
  (e: 'confirm', terminal: TerminalTelemetry): void;
}>();

const confirmedCheck = ref(false);

watch(
  () => props.terminal,
  () => {
    confirmedCheck.value = false;
  }
);

function handleConfirm() {
  if (!props.isAdmin || !props.terminal || !confirmedCheck.value || props.deleting) return;
  emit('confirm', props.terminal);
}
</script>

<template>
  <Teleport to="body">
    <div
      v-if="terminal && isAdmin"
      class="fixed inset-0 z-[60] bg-black/70 backdrop-blur-sm flex items-center justify-center p-4"
      @click.self="emit('cancel')"
    >
      <div class="bg-white dark:bg-slate-900 border border-rose-200 dark:border-rose-900/70 rounded-2xl w-full max-w-md p-6 shadow-2xl">
        <div class="flex items-start gap-3">
          <div class="w-10 h-10 rounded-xl bg-rose-100 dark:bg-rose-950/60 text-rose-600 dark:text-rose-400 flex items-center justify-center shrink-0">
            <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 7l-.867 12.142A2 2 0 0116.138 21H7.862a2 2 0 01-1.995-1.858L5 7m5 4v6m4-6v6m1-10V4a1 1 0 00-1-1h-4a1 1 0 00-1 1v3M4 7h16" />
            </svg>
          </div>
          <div>
            <h3 class="text-base font-bold text-slate-900 dark:text-white">
              {{ consolidateInto ? 'Consolidar y eliminar duplicado' : 'Eliminar equipo de Firestore' }}
            </h3>
            <p class="text-xs text-slate-500 dark:text-slate-400 mt-1">
              <template v-if="consolidateInto">
                Se conservará el historial de cambios y datos de base de datos en el registro principal
                (<strong class="font-mono">{{ consolidateInto.id }}</strong>) antes de eliminar el duplicado.
              </template>
              <template v-else>
                Esta acción borrará permanentemente el documento del terminal seleccionado. Si el agente sigue activo en el equipo, volverá a registrarse en el próximo envío.
              </template>
            </p>
          </div>
        </div>

        <div class="mt-4 p-3.5 rounded-xl bg-slate-50 dark:bg-slate-950/70 border border-slate-200 dark:border-slate-800 text-xs space-y-1.5">
          <div class="flex justify-between gap-2">
            <span class="text-slate-500">Cliente:</span>
            <span class="font-bold text-slate-900 dark:text-white truncate">{{ terminal.client_id }} · {{ terminal.client_name }}</span>
          </div>
          <div class="flex justify-between gap-2">
            <span class="text-slate-500">Hostname (Terminal):</span>
            <span class="font-mono font-semibold text-[#1976d2] dark:text-blue-400">{{ terminal.terminal_id }}</span>
          </div>
          <div class="flex justify-between gap-2">
            <span class="text-slate-500">Delegación:</span>
            <span class="font-semibold text-slate-700 dark:text-slate-300">{{ normalizeDelegation(terminal.delegation) }}</span>
          </div>
          <div class="flex justify-between gap-2">
            <span class="text-slate-500">Documento ID:</span>
            <span class="font-mono text-[11px] text-slate-600 dark:text-slate-400 truncate">{{ terminal.id || 'N/A' }}</span>
          </div>
        </div>

        <label class="mt-4 flex items-start gap-2.5 text-xs text-slate-700 dark:text-slate-300 cursor-pointer select-none">
          <input
            v-model="confirmedCheck"
            type="checkbox"
            class="mt-0.5 rounded border-slate-300 text-rose-600 focus:ring-rose-500"
          />
          <span>Confirmo que he verificado el equipo y deseo eliminarlo definitivamente.</span>
        </label>

        <div v-if="errorMsg" class="mt-3 p-2.5 rounded-lg bg-rose-50 dark:bg-rose-950/50 border border-rose-200 dark:border-rose-800 text-rose-700 dark:text-rose-300 text-xs">
          {{ errorMsg }}
        </div>

        <div class="mt-5 flex items-center justify-end gap-2.5">
          <button
            type="button"
            @click="emit('cancel')"
            :disabled="deleting"
            class="px-4 py-2 rounded-lg text-xs font-semibold bg-slate-100 hover:bg-slate-200 dark:bg-slate-800 dark:hover:bg-slate-700 text-slate-700 dark:text-slate-200 transition-colors cursor-pointer disabled:opacity-50"
          >
            Cancelar
          </button>
          <button
            type="button"
            @click="handleConfirm"
            :disabled="!confirmedCheck || deleting"
            class="px-4 py-2 rounded-lg text-xs font-semibold bg-rose-600 hover:bg-rose-700 text-white transition-colors cursor-pointer disabled:opacity-40 disabled:cursor-not-allowed"
          >
            {{ deleting ? 'Eliminando...' : 'Eliminar definitivamente' }}
          </button>
        </div>
      </div>
    </div>
  </Teleport>
</template>
