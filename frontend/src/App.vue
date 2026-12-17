<script setup lang="ts">
import { ref, computed, watch, onMounted, onUnmounted } from 'vue';
import { collection, deleteDoc, doc, onSnapshot, setDoc, type Unsubscribe } from 'firebase/firestore';
import { onAuthStateChanged, signOut, type User } from 'firebase/auth';
import { db, auth } from './firebase';
import TerminalCard from './components/TerminalCard.vue';
import ClientGroupCard from './components/ClientGroupCard.vue';
import LoginView from './components/LoginView.vue';
import ThemeToggle from './components/ThemeToggle.vue';
import RecentActivitySection from './components/RecentActivitySection.vue';
import AdminPanel from './components/AdminPanel.vue';
import TerminalDetailModal from './components/TerminalDetailModal.vue';
import DeleteTerminalModal from './components/DeleteTerminalModal.vue';
import { useUserRole } from './composables/useUserRole';
import { DELEGATION_FILTER_OPTIONS, getDelegationLabel, normalizeDelegation } from './utils/delegations';
import {
  applyTerminalEvaluation,
  hasGlobalClientClockSkew,
  normalizeLastShutdown
} from './utils/telemetryEvaluation';
import {
  buildRecentReportEntries,
  DEFAULT_RECENT_LIMIT,
  detectSessionChanges,
  type RecentLimit
} from './utils/recentActivity';
import { buildConsolidatedPrimaryPatch } from './utils/deduplication';
import { groupTerminalsByExactClient } from './utils/clientGrouping';
import type { ChangeLogEntry, SystemMetrics, TerminalTelemetry } from './types/telemetry';

// Control de sesión, autenticación y rol (ADMIN / USER)
const currentUser = ref<User | null>(null);
const authChecking = ref(true);
const { userRole, isAdmin, isDisabled, startRoleListener, stopRoleListener } = useUserRole();
const activeView = ref<'monitor' | 'admin' | 'config'>('monitor');

// Control del menú lateral en móvil y modales
const isMobileMenuOpen = ref(false);
const selectedTerminalForModal = ref<TerminalTelemetry | null>(null);
const terminalToDelete = ref<TerminalTelemetry | null>(null);
const consolidatePrimaryTarget = ref<TerminalTelemetry | null>(null);
const isDeletingTerminal = ref(false);
const deleteErrorMsg = ref('');

// Si el usuario pierde privilegios ADMIN o queda bloqueado, regresar a monitorización / limpiar
watch(isAdmin, (admin) => {
  if (!admin && activeView.value !== 'monitor') {
    activeView.value = 'monitor';
    terminalToDelete.value = null;
    consolidatePrimaryTarget.value = null;
  }
});

watch(isDisabled, (disabled) => {
  if (disabled) {
    if (unsubscribe) {
      unsubscribe();
      unsubscribe = null;
    }
    terminals.value = [];
    selectedTerminalForModal.value = null;
    terminalToDelete.value = null;
    consolidatePrimaryTarget.value = null;
  } else if (currentUser.value && !unsubscribe) {
    startTelemetryListener();
  }
});

// Bloquear el scroll de fondo cuando hay menú móvil o modal abierto
watch([isMobileMenuOpen, selectedTerminalForModal, terminalToDelete], ([drawerOpen, modalData, delModal]) => {
  if (drawerOpen || modalData !== null || delModal !== null) {
    document.body.style.overflow = 'hidden';
  } else {
    document.body.style.overflow = '';
  }
});

// Filtros y datos
const selectedDelegation = ref<string>('TODAS');
const searchQuery = ref<string>('');
const statusFilter = ref<'all' | 'optimal' | 'attention'>('all');
const recentLimit = ref<RecentLimit>(DEFAULT_RECENT_LIMIT);
const delegations = DELEGATION_FILTER_OPTIONS;

const terminals = ref<TerminalTelemetry[]>([]);
const previousTerminalsMap = new Map<string, TerminalTelemetry>();
const sessionChangesMap = ref<Map<string, ChangeLogEntry[]>>(new Map());

let unsubscribe: Unsubscribe | null = null;
let unsubscribeAuth: Unsubscribe | null = null;

// --- Variables y funciones de tiempo / desfase horario ---
const clockSkewDetected = ref(false);
let reevalInterval: number | null = null;

function recordDetectedChanges(list: TerminalTelemetry[]) {
  const nextChangesMap = new Map(sessionChangesMap.value);
  const nowIso = new Date().toISOString();
  const activeKeys = new Set<string>();

  for (const item of list) {
    const key = item.id || `${item.client_id}_${item.terminal_id}`;
    activeKeys.add(key);
    const prev = previousTerminalsMap.get(key);
    const diffs = detectSessionChanges(prev, item, nowIso);
    if (diffs.length > 0) {
      const existing = nextChangesMap.get(key) ?? [];
      nextChangesMap.set(key, [...diffs, ...existing].slice(0, 10));
    }
    previousTerminalsMap.set(key, item);
  }

  for (const key of previousTerminalsMap.keys()) {
    if (!activeKeys.has(key)) {
      previousTerminalsMap.delete(key);
    }
  }

  sessionChangesMap.value = nextChangesMap;
}

function startTelemetryListener() {
  if (unsubscribe) {
    unsubscribe();
    unsubscribe = null;
  }
  const terminalsCol = collection(db, 'terminals');
  unsubscribe = onSnapshot(
    terminalsCol,
    (snapshot) => {
      const mapped = snapshot.docs.map((docSnap) => {
        const data = docSnap.data();
        const rawTime = data.timestamp || data.last_seen;
        const normalizedShutdown = normalizeLastShutdown(data.system);

        const systemData = (data.system
          ? { ...data.system, last_shutdown: normalizedShutdown }
          : { last_shutdown: normalizedShutdown }) as SystemMetrics;

        return applyTerminalEvaluation({
          id: docSnap.id,
          device_id: data.device_id,
          machine_guid: data.machine_guid,
          agent_version: data.agent_version,
          client_id: data.client_id,
          client_name: data.client_name,
          delegation: normalizeDelegation(data.delegation),
          zone: data.zone,
          terminal_id: data.terminal_id,
          timestamp: rawTime,
          last_seen: data.last_seen,
          server_timestamp: data.server_timestamp,
          received_at: data.received_at,
          last_changes: Array.isArray(data.last_changes) ? data.last_changes : [],
          system: systemData,
          database: data.database
        });
      });

      recordDetectedChanges(mapped);
      terminals.value = mapped;
      clockSkewDetected.value = hasGlobalClientClockSkew(mapped);

      // Mantener sincronizado el terminal abierto en el modal si recibe actualización o se borra
      if (selectedTerminalForModal.value) {
        const updatedModal = mapped.find((t) => t.id === selectedTerminalForModal.value?.id);
        selectedTerminalForModal.value = updatedModal ?? null;
      }
    },
    (error) => {
      console.error('Error al escuchar Firestore:', error);
    }
  );
}

async function handleVisibilityChange() {
  if (document.visibilityState !== 'visible') return;
  try {
    const res = await fetch(`/index.html?t=${Date.now()}`, { method: 'HEAD' });
    const etag = res.headers.get('ETag');
    const savedEtag = localStorage.getItem('app_version_etag');

    if (savedEtag && etag && savedEtag !== etag) {
      localStorage.setItem('app_version_etag', etag);
      window.location.reload();
    } else if (etag) {
      localStorage.setItem('app_version_etag', etag);
    }
  } catch {
    // Error de red transitorio al comprobar versión; se reintentará en el próximo foco
  }
}

onMounted(() => {
  unsubscribeAuth = onAuthStateChanged(auth, (user) => {
    currentUser.value = user;
    authChecking.value = false;

    if (user) {
      startRoleListener(user);
      startTelemetryListener();
    } else {
      stopRoleListener();
      if (unsubscribe) {
        unsubscribe();
        unsubscribe = null;
      }
      terminals.value = [];
      previousTerminalsMap.clear();
      sessionChangesMap.value = new Map();
      selectedTerminalForModal.value = null;
      terminalToDelete.value = null;
      activeView.value = 'monitor';
      clockSkewDetected.value = false;
    }
  });

  // Reevaluación periódica cada minuto para mantener sincronizada la detección offline y de desfase
  reevalInterval = window.setInterval(() => {
    if (terminals.value.length > 0) {
      const updated = terminals.value.map((t) => applyTerminalEvaluation(t));
      recordDetectedChanges(updated);
      terminals.value = updated;
      clockSkewDetected.value = hasGlobalClientClockSkew(updated);
    }
  }, 60 * 1000);

  document.addEventListener('visibilitychange', handleVisibilityChange);
});

onUnmounted(() => {
  if (unsubscribeAuth) unsubscribeAuth();
  if (unsubscribe) unsubscribe();
  stopRoleListener();
  if (reevalInterval !== null) clearInterval(reevalInterval);
  document.removeEventListener('visibilitychange', handleVisibilityChange);
  document.body.style.overflow = '';
});

const handleLogout = async () => {
  await signOut(auth);
};

const toggleStatusFilter = (target: 'optimal' | 'attention') => {
  statusFilter.value = statusFilter.value === target ? 'all' : target;
};

function requestDeleteTerminal(terminal: TerminalTelemetry) {
  if (!isAdmin.value) return;
  deleteErrorMsg.value = '';
  consolidatePrimaryTarget.value = null;
  terminalToDelete.value = terminal;
}

function requestConsolidateTerminal(payload: { duplicate: TerminalTelemetry; primary: TerminalTelemetry }) {
  if (!isAdmin.value) return;
  deleteErrorMsg.value = '';
  consolidatePrimaryTarget.value = payload.primary;
  terminalToDelete.value = payload.duplicate;
}

async function confirmDeleteTerminal(terminal: TerminalTelemetry) {
  if (!isAdmin.value || !terminal.id) return;
  isDeletingTerminal.value = true;
  deleteErrorMsg.value = '';
  try {
    if (consolidatePrimaryTarget.value?.id && consolidatePrimaryTarget.value.id !== terminal.id) {
      const patch = buildConsolidatedPrimaryPatch(consolidatePrimaryTarget.value, terminal);
      if (Object.keys(patch).length > 0) {
        await setDoc(doc(db, 'terminals', consolidatePrimaryTarget.value.id), patch, { merge: true });
      }
    }
    await deleteDoc(doc(db, 'terminals', terminal.id));
    if (selectedTerminalForModal.value?.id === terminal.id) {
      selectedTerminalForModal.value = null;
    }
    previousTerminalsMap.delete(terminal.id);
    consolidatePrimaryTarget.value = null;
    terminalToDelete.value = null;
  } catch (err: any) {
    deleteErrorMsg.value = err?.message || 'No tienes permisos o falló la eliminación en Firestore.';
  } finally {
    isDeletingTerminal.value = false;
  }
}

// Terminales filtrados por delegación (alimenta los KPIs globales/por delegación y los últimos registros)
const delegationTerminals = computed(() => {
  return terminals.value.filter((t) => {
    return selectedDelegation.value === 'TODAS' || normalizeDelegation(t.delegation) === selectedDelegation.value;
  });
});

// Listados separados reutilizando exactamente los mismos criterios
const optimalTerminals = computed(() => {
  return delegationTerminals.value.filter((t) => t.status === 'green' && !t.isOffline);
});

const attentionTerminals = computed(() => {
  return delegationTerminals.value.filter((t) => t.status !== 'green' || t.isOffline);
});

const hasActiveSearch = computed(() => searchQuery.value.trim().length > 0);
const shouldShowResults = computed(() => hasActiveSearch.value || statusFilter.value !== 'all');

// Equipos a mostrar según el estado seleccionado y/o el buscador
const filteredTerminals = computed(() => {
  if (!shouldShowResults.value) return [];

  let baseList = delegationTerminals.value;
  if (statusFilter.value === 'optimal') {
    baseList = optimalTerminals.value;
  } else if (statusFilter.value === 'attention') {
    baseList = attentionTerminals.value;
  }

  const query = searchQuery.value.toLowerCase().trim();
  if (!query) return baseList;

  return baseList.filter((t) => {
    return (
      (t.client_name && t.client_name.toLowerCase().includes(query)) ||
      (t.client_id && t.client_id.toLowerCase().includes(query)) ||
      (t.terminal_id && t.terminal_id.toLowerCase().includes(query)) ||
      (t.device_id && t.device_id.toLowerCase().includes(query))
    );
  });
});

// Agrupación por coincidencia exacta de nombre de cliente (client_id)
const groupedFilteredClients = computed(() => {
  return groupTerminalsByExactClient(filteredTerminals.value);
});

const multiTerminalGroups = computed(() => {
  return groupedFilteredClients.value.filter((group) => group.isMultiTerminal);
});

const singleTerminalEntries = computed(() => {
  return groupedFilteredClients.value
    .filter((group) => !group.isMultiTerminal)
    .map((group) => group.terminals[0]!);
});

// Últimos 10 / 25 / 50 registros y cambios para la pantalla principal
const recentReportEntries = computed(() => {
  return buildRecentReportEntries(delegationTerminals.value, recentLimit.value, sessionChangesMap.value);
});

const activeFilterLabel = computed(() => {
  if (statusFilter.value === 'optimal') return 'Óptimos';
  if (statusFilter.value === 'attention') return 'Atención Requerida';
  return '';
});
</script>

<template>
  <!-- Carga inicial -->
  <div v-if="authChecking" class="min-h-screen flex items-center justify-center bg-[#f8fafc] dark:bg-slate-950 text-slate-500 dark:text-slate-400 text-sm">
    Cargando sesión...
  </div>

  <!-- Vista Login -->
  <LoginView v-else-if="!currentUser" />

  <!-- Dashboard Principal -->
  <div v-else class="min-h-screen bg-[#f8fafc] dark:bg-slate-950 text-slate-800 dark:text-slate-100 font-sans transition-colors duration-200">

    <!-- BARRA SUPERIOR FIJA -->
    <header class="fixed top-0 left-0 right-0 w-full pt-[env(safe-area-inset-top)] px-4 sm:px-6 pb-3 border-b border-slate-200 dark:border-slate-800 bg-white/95 dark:bg-slate-900/95 backdrop-blur-md z-30 transition-colors duration-200 shadow-sm">
      <div class="flex justify-between items-center pt-2 max-w-7xl mx-auto gap-3">
        <!-- Logo corporativo e Isotipo v2.0.0 -->
        <div class="flex items-center gap-3">
          <img src="./assets/madisaLogo.jpg" alt="Logo MADISA" class="w-9 h-9 flex-shrink-0 rounded-full object-cover"/>
          <div>
            <div class="flex items-center gap-2">
              <span class="font-bold text-base sm:text-lg text-slate-900 dark:text-white tracking-tight">MADISA</span>
              <span class="text-[10px] uppercase font-bold tracking-wider px-1.5 py-0.5 rounded bg-blue-50 dark:bg-blue-950 text-[#1976d2] dark:text-blue-400 border border-blue-200/50 dark:border-blue-800/50">
                v2.0.0
              </span>
            </div>
            <p class="text-[10px] text-slate-500 dark:text-slate-400 font-medium leading-none hidden sm:block">Telemetry Control</p>
          </div>

          <!-- Selector de vista en escritorio (solo ADMIN ve Panel de Control y Configuración) -->
          <nav v-if="isAdmin" class="hidden md:flex items-center gap-1 ml-4 bg-slate-100 dark:bg-slate-800 p-1 rounded-xl border border-slate-200 dark:border-slate-700">
            <button
              type="button"
              @click="activeView = 'monitor'"
              :class="[
                'px-3 py-1 rounded-lg text-xs font-semibold transition-colors cursor-pointer',
                activeView === 'monitor'
                  ? 'bg-white dark:bg-slate-900 text-slate-900 dark:text-white shadow-sm'
                  : 'text-slate-600 dark:text-slate-300 hover:text-slate-900 dark:hover:text-white'
              ]"
            >
              Monitorización
            </button>
            <button
              type="button"
              @click="activeView = 'admin'"
              :class="[
                'px-3 py-1 rounded-lg text-xs font-semibold transition-colors cursor-pointer',
                activeView === 'admin'
                  ? 'bg-[#1976d2] text-white shadow-sm'
                  : 'text-slate-600 dark:text-slate-300 hover:text-slate-900 dark:hover:text-white'
              ]"
            >
              Panel de Control
            </button>
            <button
              type="button"
              @click="activeView = 'config'"
              :class="[
                'px-3 py-1 rounded-lg text-xs font-semibold transition-colors cursor-pointer',
                activeView === 'config'
                  ? 'bg-[#1976d2] text-white shadow-sm'
                  : 'text-slate-600 dark:text-slate-300 hover:text-slate-900 dark:hover:text-white'
              ]"
            >
              Configuración
            </button>
          </nav>
        </div>

        <!-- MODO ESCRITORIO (>= 640px) -->
        <div class="hidden sm:flex items-center gap-2.5">
          <ThemeToggle />

          <div class="flex items-center gap-2 text-xs text-slate-600 dark:text-slate-300 bg-slate-100 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 px-3 py-1.5 rounded-lg">
            <span class="w-2 h-2 rounded-full bg-emerald-500"></span>
            <span class="font-medium truncate max-w-[150px]">{{ currentUser?.email }}</span>
            <span
              class="text-[10px] font-bold uppercase px-1.5 py-0.5 rounded border"
              :class="isAdmin
                ? 'bg-purple-100 dark:bg-purple-950/70 text-purple-700 dark:text-purple-300 border-purple-200 dark:border-purple-800'
                : 'bg-slate-200/70 dark:bg-slate-700 text-slate-600 dark:text-slate-300 border-slate-300 dark:border-slate-600'"
            >
              {{ userRole }}
            </span>
          </div>

          <button
            @click="handleLogout"
            class="text-xs text-white px-3.5 py-1.5 rounded-lg shadow-sm transition-opacity hover:opacity-90 font-medium cursor-pointer"
            style="background-color: #36618e;"
          >
            Cerrar Sesión
          </button>
        </div>

        <!-- MODO MÓVIL (< 640px) -->
        <div class="flex sm:hidden items-center gap-2">
          <span
            class="text-[10px] font-bold uppercase px-1.5 py-0.5 rounded border"
            :class="isAdmin
              ? 'bg-purple-100 dark:bg-purple-950/70 text-purple-700 dark:text-purple-300 border-purple-200 dark:border-purple-800'
              : 'bg-slate-100 dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'"
          >
            {{ userRole }}
          </span>
          <button
            @click="isMobileMenuOpen = true"
            type="button"
            aria-label="Abrir menú"
            class="p-2 rounded-lg bg-slate-100 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-slate-700 dark:text-slate-300 focus:outline-none"
          >
            <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M4 6h16M4 12h16M4 18h16" />
            </svg>
          </button>
        </div>
      </div>

      <!-- MENÚ LATERAL MÓVIL -->
      <Teleport to="body">
        <transition
          enter-active-class="transition-opacity duration-300 ease-out"
          enter-from-class="opacity-0"
          enter-to-class="opacity-100"
          leave-active-class="transition-opacity duration-200 ease-in"
          leave-from-class="opacity-100"
          leave-to-class="opacity-0"
        >
          <div
            v-if="isMobileMenuOpen"
            @click="isMobileMenuOpen = false"
            class="fixed inset-0 bg-black/60 backdrop-blur-sm z-50 sm:hidden"
          ></div>
        </transition>

        <transition
          enter-active-class="transition-transform duration-300 ease-out"
          enter-from-class="translate-x-full"
          enter-to-class="translate-x-0"
          leave-active-class="transition-transform duration-200 ease-in"
          leave-from-class="translate-x-0"
          leave-to-class="translate-x-full"
        >
          <div
            v-if="isMobileMenuOpen"
            class="fixed top-0 right-0 h-[100dvh] w-72 max-w-[80vw] bg-white dark:bg-slate-900 border-l border-slate-200 dark:border-slate-800 px-5 pt-[max(1.25rem,env(safe-area-inset-top))] pb-[max(1.5rem,env(safe-area-inset-bottom))] flex flex-col justify-between z-50 sm:hidden shadow-2xl"
          >
            <div>
              <div class="flex items-center justify-between pb-4 border-b border-slate-200 dark:border-slate-800">
                <span class="text-xs uppercase tracking-wider text-slate-400 font-semibold">Menú</span>
                <button
                  @click="isMobileMenuOpen = false"
                  aria-label="Cerrar menú"
                  class="p-2 rounded-lg bg-slate-100 dark:bg-slate-800 text-slate-500 hover:text-slate-800 dark:text-slate-400 dark:hover:text-white"
                >
                  <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                    <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12" />
                  </svg>
                </button>
              </div>

              <!-- Usuario activo y rol -->
              <div class="mt-6 flex flex-col gap-2">
                <div class="flex items-center justify-between">
                  <span class="text-[11px] text-slate-400 font-medium">Técnico</span>
                  <span
                    class="text-[10px] font-bold uppercase px-1.5 py-0.5 rounded border"
                    :class="isAdmin
                      ? 'bg-purple-100 dark:bg-purple-950/70 text-purple-700 dark:text-purple-300 border-purple-200 dark:border-purple-800'
                      : 'bg-slate-100 dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'"
                  >
                    {{ userRole }}
                  </span>
                </div>
                <div class="flex items-center gap-2.5 text-xs text-slate-800 dark:text-slate-200 bg-slate-100 dark:bg-slate-800 p-3 rounded-xl border border-slate-200 dark:border-slate-700">
                  <span class="w-2.5 h-2.5 rounded-full bg-emerald-500 flex-shrink-0 animate-pulse"></span>
                  <span class="truncate font-semibold">{{ currentUser?.email }}</span>
                </div>
              </div>

              <!-- Navegación ADMIN en móvil -->
              <div v-if="isAdmin" class="mt-5 flex flex-col gap-2">
                <span class="text-[11px] text-slate-400 font-medium">Vistas</span>
                <button
                  type="button"
                  @click="() => { activeView = 'monitor'; isMobileMenuOpen = false; }"
                  :class="[
                    'w-full text-left px-3 py-2.5 rounded-xl text-xs font-semibold border',
                    activeView === 'monitor'
                      ? 'bg-[#1976d2] text-white border-[#1976d2]'
                      : 'bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-200 border-slate-200 dark:border-slate-700'
                  ]"
                >
                  Monitorización
                </button>
                <button
                  type="button"
                  @click="() => { activeView = 'admin'; isMobileMenuOpen = false; }"
                  :class="[
                    'w-full text-left px-3 py-2.5 rounded-xl text-xs font-semibold border',
                    activeView === 'admin'
                      ? 'bg-[#1976d2] text-white border-[#1976d2]'
                      : 'bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-200 border-slate-200 dark:border-slate-700'
                  ]"
                >
                  Panel de Control
                </button>
                <button
                  type="button"
                  @click="() => { activeView = 'config'; isMobileMenuOpen = false; }"
                  :class="[
                    'w-full text-left px-3 py-2.5 rounded-xl text-xs font-semibold border',
                    activeView === 'config'
                      ? 'bg-[#1976d2] text-white border-[#1976d2]'
                      : 'bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-200 border-slate-200 dark:border-slate-700'
                  ]"
                >
                  Configuración (Usuarios)
                </button>
              </div>

              <!-- Selector de modo claro/oscuro -->
              <div class="mt-6 flex flex-col gap-2">
                <span class="text-[11px] text-slate-400 font-medium">Apariencia</span>
                <div class="flex items-center justify-between bg-slate-100 dark:bg-slate-800 p-3 rounded-xl border border-slate-200 dark:border-slate-700">
                  <span class="text-xs font-medium text-slate-700 dark:text-slate-300">Tema</span>
                  <ThemeToggle />
                </div>
              </div>
            </div>

            <div>
              <button
                @click="() => { isMobileMenuOpen = false; handleLogout(); }"
                class="w-full text-xs font-semibold text-white py-3 px-4 rounded-xl transition-opacity hover:opacity-90 flex items-center justify-center gap-2 shadow-sm"
                style="background-color: #36618e;"
              >
                <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                  <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M17 16l4-4m0 0l-4-4m4 4H7m6 4v1a3 3 0 01-3 3H6a3 3 0 01-3-3V7a3 3 0 013-3h4a3 3 0 013 3v1" />
                </svg>
                <span>Cerrar Sesión</span>
              </button>
            </div>
          </div>
        </transition>
      </Teleport>
    </header>

    <!-- CONTENIDO PRINCIPAL -->
    <main class="max-w-7xl mx-auto pt-[calc(env(safe-area-inset-top)+4.75rem)] px-4 sm:px-6 lg:px-8 pb-10">
      <!-- Encabezado y delegaciones -->
      <div class="flex flex-col md:flex-row md:items-center justify-between pb-6 border-b border-slate-200 dark:border-slate-800 gap-4">
        <div>
          <h1 class="text-2xl font-black tracking-tight text-slate-900 dark:text-white flex items-center gap-2">
            <span class="w-3 h-3 rounded-full bg-emerald-500 animate-pulse"></span>
            Madisa Telemetry Suite
          </h1>
          <p class="text-xs text-slate-500 dark:text-slate-400 mt-1">Supervisión en tiempo real de terminales TPV y servidores</p>
        </div>

        <!-- Selector rápido de vista en tablet pequeña + Filtro de delegaciones acortadas -->
        <div class="flex flex-col sm:flex-row sm:items-center gap-2 w-full md:w-auto">
          <div v-if="isAdmin" class="flex md:hidden items-center gap-1.5 flex-wrap">
            <button
              type="button"
              @click="activeView = 'monitor'"
              :class="[
                'px-3 py-1.5 rounded-lg text-xs font-semibold border',
                activeView === 'monitor'
                  ? 'bg-[#1976d2] text-white border-[#1976d2]'
                  : 'bg-white dark:bg-slate-900 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'
              ]"
            >
              Monitorización
            </button>
            <button
              type="button"
              @click="activeView = 'admin'"
              :class="[
                'px-3 py-1.5 rounded-lg text-xs font-semibold border',
                activeView === 'admin'
                  ? 'bg-[#1976d2] text-white border-[#1976d2]'
                  : 'bg-white dark:bg-slate-900 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'
              ]"
            >
              Panel de Control
            </button>
            <button
              type="button"
              @click="activeView = 'config'"
              :class="[
                'px-3 py-1.5 rounded-lg text-xs font-semibold border',
                activeView === 'config'
                  ? 'bg-[#1976d2] text-white border-[#1976d2]'
                  : 'bg-white dark:bg-slate-900 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'
              ]"
            >
              Configuración
            </button>
          </div>

          <div v-if="activeView === 'monitor' && !isDisabled" class="flex items-center gap-1.5 overflow-x-auto no-scrollbar w-full md:w-auto pb-1">
            <button
              v-for="del in delegations"
              :key="del"
              @click="selectedDelegation = del"
              :title="del === 'TODAS' ? 'Todas las delegaciones' : getDelegationLabel(del)"
              :class="[
                'px-3 py-1.5 rounded-lg text-xs font-semibold tracking-wide transition-all whitespace-nowrap border cursor-pointer',
                selectedDelegation === del
                  ? 'bg-[#1976d2] text-white border-[#1976d2] shadow-sm'
                  : 'bg-white dark:bg-slate-900 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700 hover:bg-slate-50 dark:hover:bg-slate-800'
              ]"
            >
              {{ del }}
            </button>
          </div>
        </div>
      </div>

      <!-- CUENTA INHABILITADA / BLOQUEADA DESDE CONFIGURACIÓN -->
      <div
        v-if="isDisabled"
        class="mt-8 bg-white dark:bg-slate-900 border border-rose-200 dark:border-rose-900/60 rounded-2xl p-8 text-center shadow-sm max-w-lg mx-auto"
      >
        <h2 class="text-base font-bold text-rose-700 dark:text-rose-400">Acceso Inhabilitado / Bloqueado</h2>
        <p class="text-xs text-slate-500 dark:text-slate-400 mt-2">
          Un administrador ha inhabilitado y bloqueado el acceso de esta cuenta (<strong class="font-mono">{{ currentUser?.email }}</strong>). Contacta con soporte si necesitas rehabilitarla.
        </p>
        <button
          type="button"
          @click="handleLogout"
          class="mt-5 px-4 py-2 rounded-lg text-xs font-semibold text-white cursor-pointer"
          style="background-color: #36618e;"
        >
          Cerrar Sesión
        </button>
      </div>

      <!-- VISTA PANEL DE CONTROL / CONFIGURACIÓN (Solo ADMIN) -->
      <div v-else-if="(activeView === 'admin' || activeView === 'config') && isAdmin" class="mt-6">
        <AdminPanel
          :is-admin="isAdmin"
          :current-user-uid="currentUser.uid"
          :terminals="terminals"
          :initial-tab="activeView === 'config' ? 'roles' : 'devices'"
          @tab-change="(tab) => { activeView = tab === 'roles' ? 'config' : 'admin'; }"
          @request-delete="requestDeleteTerminal"
          @request-consolidate="requestConsolidateTerminal"
          @select-terminal="selectedTerminalForModal = $event"
        />
      </div>

      <!-- VISTA MONITORIZACIÓN -->
      <template v-else>
        <!-- Aviso automático si el reloj del portátil cliente está adelantado/desfasado -->
        <div
          v-if="clockSkewDetected"
          class="mt-4 p-3.5 rounded-xl bg-amber-50 dark:bg-amber-950/40 border border-amber-300 dark:border-amber-800 text-amber-800 dark:text-amber-300 text-xs flex items-center justify-between gap-3"
        >
          <div class="flex items-center gap-2">
            <span class="font-bold text-sm">🕒 Reloj del equipo desfasado:</span>
            <span>Todos los terminales figuran como Offline porque la hora o zona horaria de este ordenador está adelantada respecto a la hora real. Activa la sincronización automática de hora en Windows.</span>
          </div>
        </div>

        <!-- Tarjetas de resumen interactivas -->
        <section class="grid grid-cols-3 gap-2.5 sm:gap-4 my-6 items-stretch">
          <!-- Total Registrados -->
          <button
            type="button"
            @click="statusFilter = 'all'"
            :aria-pressed="statusFilter === 'all'"
            :class="[
              'box-border h-full flex flex-col items-center justify-between p-3 sm:p-4 rounded-xl border text-center shadow-sm transition-colors duration-150 cursor-pointer focus:outline-none',
              statusFilter === 'all'
                ? 'bg-white dark:bg-slate-900 border-[#1976d2] dark:border-blue-500 ring-2 ring-[#1976d2]/25'
                : 'bg-white dark:bg-slate-900 border-slate-200 dark:border-slate-800 hover:border-slate-300 dark:hover:border-slate-700'
            ]"
          >
            <span class="h-8 sm:h-5 flex items-center justify-center text-[11px] sm:text-xs text-slate-500 dark:text-slate-400 font-medium leading-tight">
              Total Registrados
            </span>
            <span class="text-2xl font-bold leading-none my-2 text-slate-900 dark:text-white">
              {{ delegationTerminals.length }}
            </span>
            <span class="h-7 sm:h-4 flex items-center justify-center text-[9px] sm:text-[10px] font-semibold uppercase tracking-wider leading-tight text-slate-400 dark:text-slate-500">
              {{ statusFilter === 'all' ? 'Vista general' : 'Mostrar todos' }}
            </span>
          </button>

          <!-- Óptimos -->
          <button
            type="button"
            @click="toggleStatusFilter('optimal')"
            :aria-pressed="statusFilter === 'optimal'"
            :class="[
              'box-border h-full flex flex-col items-center justify-between p-3 sm:p-4 rounded-xl border text-center text-emerald-700 dark:text-emerald-400 shadow-sm transition-colors duration-150 cursor-pointer focus:outline-none',
              statusFilter === 'optimal'
                ? 'bg-emerald-100/70 dark:bg-emerald-950/50 border-emerald-500 dark:border-emerald-400 ring-2 ring-emerald-500/30'
                : 'bg-emerald-50 dark:bg-emerald-950/20 border-emerald-200 dark:border-emerald-800/40 hover:border-emerald-400 dark:hover:border-emerald-700'
            ]"
          >
            <span class="h-8 sm:h-5 flex items-center justify-center text-[11px] sm:text-xs opacity-90 font-medium leading-tight">
              Óptimos
            </span>
            <span class="text-2xl font-bold leading-none my-2">
              {{ optimalTerminals.length }}
            </span>
            <span class="h-7 sm:h-4 flex items-center justify-center text-[9px] sm:text-[10px] font-semibold uppercase tracking-wider leading-tight opacity-80">
              {{ statusFilter === 'optimal' ? 'Viendo listado' : 'Ver equipos' }}
            </span>
          </button>

          <!-- Atención Requerida -->
          <button
            type="button"
            @click="toggleStatusFilter('attention')"
            :aria-pressed="statusFilter === 'attention'"
            :class="[
              'box-border h-full flex flex-col items-center justify-between p-3 sm:p-4 rounded-xl border text-center text-rose-700 dark:text-rose-400 shadow-sm transition-colors duration-150 cursor-pointer focus:outline-none',
              statusFilter === 'attention'
                ? 'bg-rose-100/70 dark:bg-rose-950/50 border-rose-500 dark:border-rose-400 ring-2 ring-rose-500/30'
                : 'bg-rose-50 dark:bg-rose-950/20 border-rose-200 dark:border-rose-800/40 hover:border-rose-400 dark:hover:border-rose-700'
            ]"
          >
            <span class="h-8 sm:h-5 flex items-center justify-center text-[11px] sm:text-xs opacity-90 font-medium leading-tight">
              Atención Requerida
            </span>
            <span class="text-2xl font-bold leading-none my-2">
              {{ attentionTerminals.length }}
            </span>
            <span class="h-7 sm:h-4 flex items-center justify-center text-[9px] sm:text-[10px] font-semibold uppercase tracking-wider leading-tight opacity-80">
              {{ statusFilter === 'attention' ? 'Viendo listado' : 'Ver equipos' }}
            </span>
          </button>
        </section>

        <!-- BUSCADOR PRINCIPAL DE CLIENTES -->
        <section class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl p-5 sm:p-6 shadow-sm mb-6">
          <label for="client-search" class="block text-xs font-bold uppercase tracking-wider text-slate-500 dark:text-slate-400 mb-2">
            Consulta de Equipos por Cliente
          </label>

          <div class="relative">
            <svg class="w-5 h-5 text-slate-400 absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M21 21l-6-6m2-5a7 7 0 11-14 0 7 7 0 0114 0z" />
            </svg>
            <input
              id="client-search"
              v-model="searchQuery"
              type="text"
              placeholder="Escribe el nombre del cliente, código (ej. A9C...) o ID de terminal..."
              class="w-full bg-slate-50 dark:bg-slate-950 border border-slate-300 dark:border-slate-700 text-sm rounded-xl pl-11 pr-10 py-3 text-slate-900 dark:text-white placeholder-slate-400 focus:outline-none focus:border-[#1976d2] focus:ring-2 focus:ring-[#1976d2]/15 transition-all"
            />
            <button
              v-if="searchQuery"
              @click="searchQuery = ''"
              type="button"
              aria-label="Limpiar búsqueda"
              class="absolute right-3 top-1/2 -translate-y-1/2 p-1 rounded-lg text-slate-400 hover:text-slate-700 dark:hover:text-white hover:bg-slate-200/60 dark:hover:bg-slate-800 transition-colors"
            >
              ✕
            </button>
          </div>

          <div v-if="shouldShowResults" class="mt-3 flex items-center justify-between text-xs text-slate-500 dark:text-slate-400">
            <span>
              Mostrando <strong class="text-slate-800 dark:text-slate-200">{{ filteredTerminals.length }}</strong>
              {{ filteredTerminals.length === 1 ? 'equipo' : 'equipos' }}
              <template v-if="multiTerminalGroups.length > 0">
                en <strong class="text-slate-800 dark:text-slate-200">{{ groupedFilteredClients.length }}</strong>
                {{ groupedFilteredClients.length === 1 ? 'cliente' : 'clientes' }}
              </template>
              <template v-if="statusFilter !== 'all'"> en estado <strong>{{ activeFilterLabel }}</strong></template>
              <template v-if="selectedDelegation !== 'TODAS'"> ({{ selectedDelegation }})</template>
            </span>
          </div>
        </section>

        <!-- PANTALLA PRINCIPAL: ÚLTIMOS 10 / 25 / 50 REGISTROS Y CAMBIOS -->
        <RecentActivitySection
          v-if="!shouldShowResults"
          :entries="recentReportEntries"
          :limit="recentLimit"
          :total-available="delegationTerminals.length"
          :selected-delegation="selectedDelegation"
          @update:limit="recentLimit = $event"
          @select="selectedTerminalForModal = $event"
        />

        <!-- RESULTADOS DE BÚSQUEDA O FILTRO DE ESTADO -->
        <section v-else-if="filteredTerminals.length === 0" class="text-center py-14 px-4 bg-white dark:bg-slate-900 rounded-2xl border border-slate-200 dark:border-slate-800 text-slate-400 dark:text-slate-500 text-sm">
          <template v-if="hasActiveSearch">
            No se encontraron equipos para "<span class="font-semibold text-slate-600 dark:text-slate-300">{{ searchQuery }}</span>"
            <template v-if="statusFilter !== 'all'"> en estado {{ activeFilterLabel }}</template>
            <template v-if="selectedDelegation !== 'TODAS'"> ({{ selectedDelegation }})</template>.
          </template>
          <template v-else>
            No hay equipos disponibles en estado <span class="font-semibold text-slate-600 dark:text-slate-300">{{ activeFilterLabel }}</span>
            <template v-if="selectedDelegation !== 'TODAS'"> en {{ selectedDelegation }}</template>.
          </template>
        </section>

        <div v-else class="space-y-6">
          <!-- Clientes con múltiples equipos agrupados por nombre exacto -->
          <section v-if="multiTerminalGroups.length > 0" class="space-y-3">
            <div class="flex items-center justify-between">
              <h2 class="text-xs font-bold uppercase tracking-wider text-slate-500 dark:text-slate-400">
                Clientes con múltiples equipos ({{ multiTerminalGroups.length }})
              </h2>
            </div>
            <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-4 items-start">
              <ClientGroupCard
                v-for="group in multiTerminalGroups"
                :key="group.key"
                :group="group"
                @select="selectedTerminalForModal = $event"
              />
            </div>
          </section>

          <!-- Equipos individuales -->
          <section v-if="singleTerminalEntries.length > 0" class="space-y-3">
            <div v-if="multiTerminalGroups.length > 0" class="flex items-center justify-between">
              <h2 class="text-xs font-bold uppercase tracking-wider text-slate-500 dark:text-slate-400">
                Equipos individuales ({{ singleTerminalEntries.length }})
              </h2>
            </div>
            <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-4">
              <TerminalCard
                v-for="terminal in singleTerminalEntries"
                :key="terminal.id || `${terminal.client_id}_${terminal.terminal_id}`"
                :terminal="terminal"
                @select="selectedTerminalForModal = $event"
              />
            </div>
          </section>
        </div>
      </template>
    </main>

    <!-- MODAL DE DETALLE COMPLETO DEL EQUIPO -->
    <TerminalDetailModal
      :terminal="selectedTerminalForModal"
      @close="selectedTerminalForModal = null"
    />

    <!-- MODAL DE CONFIRMACIÓN DE BORRADO (Solo ADMIN) -->
    <DeleteTerminalModal
      :terminal="terminalToDelete"
      :consolidate-into="consolidatePrimaryTarget"
      :is-admin="isAdmin"
      :deleting="isDeletingTerminal"
      :error-msg="deleteErrorMsg"
      @cancel="() => { terminalToDelete = null; consolidatePrimaryTarget = null; }"
      @confirm="confirmDeleteTerminal"
    />
  </div>
</template>
