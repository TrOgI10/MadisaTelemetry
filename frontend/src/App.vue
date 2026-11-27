<script setup lang="ts">
import { ref, computed, watch, onMounted, onUnmounted } from 'vue';
import { collection, onSnapshot, type Unsubscribe } from "firebase/firestore";
import { onAuthStateChanged, signOut, type User } from 'firebase/auth';
import { db, auth } from "./firebase";
import TerminalCard from './components/TerminalCard.vue';
import LoginView from './components/LoginView.vue';
import ThemeToggle from './components/ThemeToggle.vue';
import type { TerminalTelemetry, HealthStatus, LastShutdownInfo, Delegation, SystemMetrics } from './types/telemetry';

// Control de sesión y autenticación
const currentUser = ref<User | null>(null);
const authChecking = ref(true);

// Control del menú lateral en móvil y modal
const isMobileMenuOpen = ref(false);
const selectedTerminalForModal = ref<TerminalTelemetry | null>(null);

// Bloquear el scroll de fondo
watch([isMobileMenuOpen, selectedTerminalForModal], ([drawerOpen, modalData]) => {
  if (drawerOpen || modalData !== null) {
    document.body.style.overflow = 'hidden';
  } else {
    document.body.style.overflow = '';
  }
});

// Filtros y datos
const selectedDelegation = ref<string>('TODAS');
const searchQuery = ref<string>('');
const statusFilter = ref<'all' | 'optimal' | 'attention'>('all');
const delegations: readonly ('TODAS' | Delegation)[] = ['TODAS', 'PALMA', 'MADRID', 'BARCELONA', 'IBIZA', 'MENORCA'];

const terminals = ref<TerminalTelemetry[]>([]);
let unsubscribe: Unsubscribe | null = null;
let unsubscribeAuth: Unsubscribe | null = null;

// --- Variables y funciones de tiempo / desfase horario ---
const clockSkewDetected = ref(false);
let reevalInterval: number | null = null;
const CLOCK_SKEW_THRESHOLD_MS = 10 * 60 * 1000; // 10 minutos

// Normaliza string ISO, número epoch o Firestore Timestamp a milisegundos UTC
function parseTimestampMs(rawTimestamp: any): number | null {
  if (!rawTimestamp) return null;
  if (typeof rawTimestamp === 'number') return rawTimestamp;
  if (typeof rawTimestamp?.toMillis === 'function') return rawTimestamp.toMillis();
  if (typeof rawTimestamp === 'string') {
    const parsed = Date.parse(rawTimestamp);
    return Number.isNaN(parsed) ? null : parsed;
  }
  return null;
}

// Prioriza fecha de recepción/servidor si viene en el documento; si no, usa la hora actual
function getReferenceNowMs(data: any): number {
  const serverRaw = data?.server_timestamp ?? data?.received_at;
  const serverMs = parseTimestampMs(serverRaw);
  return serverMs !== null ? serverMs : Date.now();
}

// Detecta si el reporte del cliente tiene desfase horario (> 10 min adelantado o atrasado)
function detectClientClockSkew(rawTimestamp: any, referenceNowMs: number): boolean {
  const reportMs = parseTimestampMs(rawTimestamp);
  if (reportMs === null) return false;
  return Math.abs(reportMs - referenceNowMs) > CLOCK_SKEW_THRESHOLD_MS;
}

// Formatea de forma segura strings ISO, números epoch o Timestamps de Firestore
function formatReportTime(rawTimestamp: any): string {
  const ms = parseTimestampMs(rawTimestamp);
  return ms !== null ? new Date(ms).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : 'N/A';
}

function formatShutdownDate(rawTimestamp: any): string {
  const ms = parseTimestampMs(rawTimestamp);
  return ms !== null
    ? new Date(ms).toLocaleString([], { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' })
    : '';
}

// Normaliza de forma segura el motivo del último apagado/reinicio registrado en Windows
function normalizeLastShutdown(system: any): LastShutdownInfo | null {
  const raw = system?.last_shutdown;
  if (!raw || typeof raw !== 'object' || !raw.label || raw.category === 'unknown') {
    return null;
  }
  return {
    event_id: raw.event_id ?? null,
    category: raw.category ?? 'unknown',
    label: String(raw.label),
    detail: raw.detail ? String(raw.detail) : '',
    occurred_at: raw.occurred_at ?? null
  };
}

// Lógica de cálculo de semáforo blindada
function evaluateStatus(
  system: any,
  rawTimestamp?: any,
  referenceNowMs: number = Date.now()
): { status: HealthStatus; isOffline: boolean; lastUpdateMs: number | null } {
  const lastUpdateMs = parseTimestampMs(rawTimestamp);

  // 1. Regla de desconexión: > 15 minutos desde el último reporte
  if (lastUpdateMs !== null) {
    const diffMinutes = (referenceNowMs - lastUpdateMs) / (1000 * 60);

    if (diffMinutes > 15) {
      return { status: 'red', isOffline: true, lastUpdateMs };
    }
  }

  // 2. Reglas de salud del sistema
  if (!system) return { status: 'red', isOffline: false, lastUpdateMs };
  if (system.sql_service_status !== 'Running' && system.sql_service_status !== 'NotInstalled') {
    return { status: 'red', isOffline: false, lastUpdateMs };
  }
  if (system.disk_c_percent_free < 5) return { status: 'red', isOffline: false, lastUpdateMs };
  if (system.disk_c_percent_free <= 15 || system.cpu_usage_percent > 85) {
    return { status: 'amber', isOffline: false, lastUpdateMs };
  }

  return { status: 'green', isOffline: false, lastUpdateMs };
}

// Comprueba si el 100% de los equipos parecen Offline por desfase del reloj del portátil cliente
function checkClientClockSkew(list: TerminalTelemetry[]) {
  if (list.length < 2) {
    clockSkewDetected.value = false;
    return;
  }
  const allOffline = list.every(t => t.isOffline);
  if (!allOffline) {
    clockSkewDetected.value = false;
    return;
  }

  // Si todos están offline pero sus reportes son recientes entre sí (< 20 min de diferencia entre el más nuevo y el más antiguo)
  const timestamps = list
    .map(t => parseTimestampMs(t.timestamp))
    .filter((ms): ms is number => ms !== null);

  if (timestamps.length >= 2) {
    const newest = Math.max(...timestamps);
    const oldest = Math.min(...timestamps);
    const spreadMinutes = (newest - oldest) / (1000 * 60);
    clockSkewDetected.value = spreadMinutes <= 20;
  } else {
    clockSkewDetected.value = false;
  }
}

function applyTerminalEvaluation(terminal: TerminalTelemetry): TerminalTelemetry {
  const refNowMs = getReferenceNowMs(terminal);
  const evaluation = evaluateStatus(terminal.system, terminal.timestamp, refNowMs);
  const hasClockSkew = detectClientClockSkew(terminal.timestamp, refNowMs);
  return {
    ...terminal,
    status: evaluation.status,
    isOffline: evaluation.isOffline,
    hasClockSkew
  };
}

function startTelemetryListener() {
  const terminalsCol = collection(db, 'terminals');
  unsubscribe = onSnapshot(terminalsCol, (snapshot) => {
    const mapped = snapshot.docs.map((docSnap) => {
      const data = docSnap.data();
      const rawTime = data.timestamp || data.last_seen;
      const normalizedShutdown = normalizeLastShutdown(data.system);

      const systemData = (data.system
        ? { ...data.system, last_shutdown: normalizedShutdown }
        : { last_shutdown: normalizedShutdown }) as SystemMetrics;

      return applyTerminalEvaluation({
        id: docSnap.id,
        client_id: data.client_id,
        client_name: data.client_name,
        delegation: data.delegation,
        zone: data.zone,
        terminal_id: data.terminal_id,
        timestamp: rawTime,
        server_timestamp: data.server_timestamp,
        received_at: data.received_at,
        system: systemData,
        database: data.database
      });
    });

    terminals.value = mapped;
    checkClientClockSkew(mapped);
  }, (error) => {
    console.error("Error al escuchar Firestore:", error);
  });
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
      startTelemetryListener();
    } else {
      if (unsubscribe) {
        unsubscribe();
        unsubscribe = null;
      }
      terminals.value = [];
      selectedTerminalForModal.value = null;
      clockSkewDetected.value = false;
    }
  });

  // Reevaluación periódica cada minuto para mantener sincronizada la detección offline y de desfase
  reevalInterval = window.setInterval(() => {
    if (terminals.value.length > 0) {
      const updated = terminals.value.map(applyTerminalEvaluation);
      terminals.value = updated;
      checkClientClockSkew(updated);
    }
  }, 60 * 1000);

  document.addEventListener('visibilitychange', handleVisibilityChange);
});

onUnmounted(() => {
  if (unsubscribeAuth) unsubscribeAuth();
  if (unsubscribe) unsubscribe();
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

// Terminales filtrados por delegación (alimenta los KPIs globales/por delegación)
const delegationTerminals = computed(() => {
  return terminals.value.filter((t) => {
    return selectedDelegation.value === 'TODAS' || t.delegation === selectedDelegation.value;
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
      (t.terminal_id && t.terminal_id.toLowerCase().includes(query))
    );
  });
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
      <div class="flex justify-between items-center pt-2 max-w-7xl mx-auto">
        <!-- Logo corporativo e Isotipo V1.3.0 -->
        <div class="flex items-center gap-3">
          <img src="./assets/madisaLogo.jpg" alt="Logo MADISA" class="w-9 h-9 flex-shrink-0 rounded-full object-cover"/>
          <div>
            <div class="flex items-center gap-2">
              <span class="font-bold text-base sm:text-lg text-slate-900 dark:text-white tracking-tight">MADISA</span>
              <span class="text-[10px] uppercase font-bold tracking-wider px-1.5 py-0.5 rounded bg-blue-50 dark:bg-blue-950 text-[#1976d2] dark:text-blue-400 border border-blue-200/50 dark:border-blue-800/50">
                v1.3.0
              </span>
            </div>
            <p class="text-[10px] text-slate-500 dark:text-slate-400 font-medium leading-none hidden sm:block">Telemetry Control</p>
          </div>
        </div>

        <!-- MODO ESCRITORIO (>= 640px): Sin cambios -->
        <div class="hidden sm:flex items-center gap-3">
          <ThemeToggle />

          <div class="flex items-center gap-2 text-xs text-slate-600 dark:text-slate-300 bg-slate-100 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 px-3 py-1.5 rounded-lg">
            <span class="w-2 h-2 rounded-full bg-emerald-500"></span>
            <span class="font-medium truncate max-w-[160px]">{{ currentUser?.email }}</span>
          </div>

          <button 
            @click="handleLogout" 
            class="text-xs text-white px-3.5 py-1.5 rounded-lg shadow-sm transition-opacity hover:opacity-90 font-medium"
            style="background-color: #36618e;"
          >
            Cerrar Sesión
          </button>
        </div>

        <!-- MODO MÓVIL (< 640px): Solo botón hamburguesa -->
        <div class="flex sm:hidden items-center">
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

              <!-- Usuario activo -->
              <div class="mt-6 flex flex-col gap-2">
                <span class="text-[11px] text-slate-400 font-medium">Técnico</span>
                <div class="flex items-center gap-2.5 text-xs text-slate-800 dark:text-slate-200 bg-slate-100 dark:bg-slate-800 p-3 rounded-xl border border-slate-200 dark:border-slate-700">
                  <span class="w-2.5 h-2.5 rounded-full bg-emerald-500 flex-shrink-0 animate-pulse"></span>
                  <span class="truncate font-semibold">{{ currentUser?.email }}</span>
                </div>
              </div>

              <!-- Selector de modo claro/oscuro reubicado en móvil -->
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

        <!-- Filtro de delegaciones estilo V1.3.0 (#1976d2) -->
        <div class="flex items-center gap-1.5 overflow-x-auto no-scrollbar w-full md:w-auto pb-1">
          <button
            v-for="del in delegations"
            :key="del"
            @click="selectedDelegation = del"
            :class="[
              'px-3 py-1.5 rounded-lg text-xs font-semibold tracking-wide transition-all whitespace-nowrap border',
              selectedDelegation === del
                ? 'bg-[#1976d2] text-white border-[#1976d2] shadow-sm'
                : 'bg-white dark:bg-slate-900 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700 hover:bg-slate-50 dark:hover:bg-slate-800'
            ]"
          >
            {{ del }}
          </button>
        </div>
      </div>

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

      <!-- Tarjetas de resumen interactivas (Estructura común, misma altura y números perfectamente alineados) -->
      <section class="grid grid-cols-3 gap-2.5 sm:gap-4 my-6 items-stretch">
        <!-- Total Registrados (Restablece vista general y quita cualquier filtro de estado) -->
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
            <template v-if="statusFilter !== 'all'"> en estado <strong>{{ activeFilterLabel }}</strong></template>
            <template v-if="selectedDelegation !== 'TODAS'"> ({{ selectedDelegation }})</template>
          </span>
        </div>
      </section>

      <!-- RESULTADOS DE BÚSQUEDA O FILTRO DE ESTADO -->
      <section v-if="!shouldShowResults" class="text-center py-14 px-4 bg-white/60 dark:bg-slate-900/40 rounded-2xl border border-dashed border-slate-300 dark:border-slate-800">
        <div class="w-12 h-12 rounded-full bg-blue-50 dark:bg-blue-950/60 text-[#1976d2] dark:text-blue-400 flex items-center justify-center mx-auto mb-3 border border-blue-200/60 dark:border-blue-800/60">
          <svg class="w-6 h-6" fill="none" stroke="currentColor" viewBox="0 0 24 24">
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M21 21l-6-6m2-5a7 7 0 11-14 0 7 7 0 0114 0z" />
          </svg>
        </div>
        <h2 class="text-sm font-bold text-slate-800 dark:text-slate-200">Busca un cliente o selecciona un estado</h2>
        <p class="text-xs text-slate-500 dark:text-slate-400 mt-1 max-w-md mx-auto">
          Introduce el nombre comercial o código de cliente en el buscador superior, o haz clic en <strong>Óptimos</strong> / <strong>Atención Requerida</strong> para listar sus equipos.
        </p>
      </section>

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

      <section v-else class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-4">
        <TerminalCard
          v-for="terminal in filteredTerminals"
          :key="terminal.id || `${terminal.client_id}_${terminal.terminal_id}`"
          :terminal="terminal"
          @select="selectedTerminalForModal = $event"
        />
      </section>
    </main>

    <!-- MODAL DE DETALLE COMPLETO DEL EQUIPO -->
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
          v-if="selectedTerminalForModal" 
          class="fixed inset-0 z-50 bg-black/60 backdrop-blur-sm flex items-center justify-center p-4"
          @click.self="selectedTerminalForModal = null"
        >
          <div class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl w-full max-w-lg p-6 shadow-2xl relative max-h-[90dvh] overflow-y-auto no-scrollbar">
            
            <!-- Cabecera del modal -->
            <div class="flex items-start justify-between border-b border-slate-200 dark:border-slate-800 pb-4 gap-3">
              <div>
                <div class="flex items-center gap-2 flex-wrap">
                  <span 
                    class="w-2.5 h-2.5 rounded-full shrink-0"
                    :class="{
                      'bg-emerald-500': selectedTerminalForModal.status === 'green' && !selectedTerminalForModal.isOffline,
                      'bg-amber-500': selectedTerminalForModal.status === 'amber' && !selectedTerminalForModal.isOffline,
                      'bg-rose-500 animate-pulse': selectedTerminalForModal.status === 'red' || selectedTerminalForModal.isOffline
                    }"
                  ></span>
                  <h3 class="text-lg font-bold text-slate-900 dark:text-white">{{ selectedTerminalForModal.client_id }}</h3>
                  <span 
                    v-if="selectedTerminalForModal.isOffline" 
                    class="text-[10px] font-bold px-1.5 py-0.5 rounded bg-rose-100 dark:bg-rose-900/60 text-rose-700 dark:text-rose-300 border border-rose-300 dark:border-rose-700 uppercase animate-pulse"
                  >
                    Offline
                  </span>
                </div>
                <p class="text-xs text-slate-500 dark:text-slate-400 mt-1">
                  {{ selectedTerminalForModal.client_name }} · {{ selectedTerminalForModal.delegation }} · Terminal:
                  <span class="font-mono font-bold text-[#1976d2] dark:text-blue-400">{{ selectedTerminalForModal.terminal_id }}</span>
                </p>
              </div>
              <button
                type="button"
                @click="selectedTerminalForModal = null"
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
              v-if="selectedTerminalForModal.isOffline" 
              class="mt-4 p-3 rounded-xl bg-rose-50 dark:bg-rose-950/40 border border-rose-200 dark:border-rose-900/60 text-rose-700 dark:text-rose-300 text-xs flex items-center gap-2"
            >
              <span class="font-bold">⚠️ Sin respuesta:</span> El TPV no emite telemetría desde hace más de 15 minutos (apagado o sin conexion a internet).
            </div>

            <!-- Aviso de desfase horario en el modal -->
            <div 
              v-if="selectedTerminalForModal.hasClockSkew" 
              class="mt-3 p-3 rounded-xl bg-amber-50 dark:bg-amber-950/40 border border-amber-300 dark:border-amber-800 text-amber-800 dark:text-amber-300 text-xs flex items-center gap-2"
            >
              <span class="font-bold">🕒</span>
              <span>Este cliente tiene la hora mal puesta</span>
            </div>

            <!-- Último motivo de apagado / reinicio registrado en Windows -->
            <div
              v-if="selectedTerminalForModal.system?.last_shutdown?.label && selectedTerminalForModal.system.last_shutdown.category !== 'unknown'"
              class="mt-3 p-3 rounded-xl border text-xs flex items-start justify-between gap-3"
              :class="selectedTerminalForModal.system.last_shutdown.category === 'power_loss'
                ? 'bg-amber-50 dark:bg-amber-950/35 border-amber-300 dark:border-amber-800/70 text-amber-900 dark:text-amber-200'
                : 'bg-slate-50 dark:bg-slate-800/60 border-slate-200 dark:border-slate-700/60 text-slate-700 dark:text-slate-300'"
            >
              <div class="min-w-0">
                <div class="font-semibold flex items-center gap-1.5">
                  <span>{{ selectedTerminalForModal.system.last_shutdown.category === 'power_loss' ? '⚡' : '🔄' }}</span>
                  <span>Último apagado/reinicio: {{ selectedTerminalForModal.system.last_shutdown.label }}</span>
                </div>
                <p v-if="selectedTerminalForModal.system.last_shutdown.detail" class="text-[11px] opacity-80 mt-0.5">
                  {{ selectedTerminalForModal.system.last_shutdown.detail }}
                </p>
              </div>
              <span
                v-if="selectedTerminalForModal.system.last_shutdown.occurred_at"
                class="font-mono text-[10px] opacity-75 shrink-0"
              >
                {{ formatShutdownDate(selectedTerminalForModal.system.last_shutdown.occurred_at) }}
              </span>
            </div>

            <!-- Métricas de Hardware y Servicio -->
            <div class="mt-4 grid grid-cols-2 gap-2.5 text-xs">
              <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
                <span class="text-[10px] text-slate-400 uppercase font-semibold block">CPU</span>
                <span class="font-mono text-base font-bold text-slate-800 dark:text-white">
                  {{ selectedTerminalForModal.system.cpu_usage_percent }}%
                </span>
              </div>

              <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
                <span class="text-[10px] text-slate-400 uppercase font-semibold block">RAM</span>
                <span class="font-mono text-base font-bold text-slate-800 dark:text-white">
                  {{ selectedTerminalForModal.system.ram_usage_percent ?? Math.round((selectedTerminalForModal.system.ram_used_gb / selectedTerminalForModal.system.ram_total_gb) * 100) }}%
                </span>
                <span class="text-[11px] text-slate-400 block truncate">
                  {{ selectedTerminalForModal.system.ram_used_gb }}/{{ selectedTerminalForModal.system.ram_total_gb }} GB
                </span>
              </div>

              <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
                <span class="text-[10px] text-slate-400 uppercase font-semibold block">Disco C: Libre</span>
                <span class="font-mono text-base font-bold text-slate-800 dark:text-white">
                  {{ selectedTerminalForModal.system.disk_c_percent_free }}%
                </span>
                <span class="text-[11px] text-slate-400 block truncate">
                  {{ selectedTerminalForModal.system.disk_c_free_gb !== undefined ? `${selectedTerminalForModal.system.disk_c_free_gb} GB` : 'N/A' }}
                </span>
              </div>

              <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200/70 dark:border-slate-700/60">
                <span class="text-[10px] text-slate-400 uppercase font-semibold block">SQL Server</span>
                <span
                  :class="[
                    'font-mono text-base font-bold',
                    selectedTerminalForModal.system.sql_service_status === 'Running'
                      ? 'text-emerald-600 dark:text-emerald-400'
                      : 'text-rose-600 dark:text-rose-400'
                  ]"
                >
                  {{ selectedTerminalForModal.system.sql_service_status }}
                </span>
              </div>
            </div>

            <!-- Estado de actividad y hora del último reporte -->
            <div class="mt-3 bg-slate-50 dark:bg-slate-800/40 px-3.5 py-2.5 rounded-xl border border-slate-200/70 dark:border-slate-700/60 flex items-center justify-between text-xs text-slate-500 dark:text-slate-400">
              <div class="flex items-center gap-1.5">
                <span
                  class="inline-block w-2 h-2 rounded-full"
                  :class="{
                    'bg-emerald-500': selectedTerminalForModal.status === 'green' && !selectedTerminalForModal.isOffline,
                    'bg-amber-500': selectedTerminalForModal.status === 'amber' && !selectedTerminalForModal.isOffline,
                    'bg-rose-500 animate-pulse': selectedTerminalForModal.status === 'red' || selectedTerminalForModal.isOffline
                  }"
                ></span>
                <span>Activo:</span>
                <strong class="font-mono text-slate-700 dark:text-slate-200">
                  {{ selectedTerminalForModal.system.uptime_human || selectedTerminalForModal.system.uptime_formatted || 'Desconocido' }}
                </strong>
              </div>
              <span>
                Último reporte:
                <strong class="font-mono text-slate-700 dark:text-slate-200">
                  {{ formatReportTime(selectedTerminalForModal.timestamp) }}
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
                  {{ selectedTerminalForModal.system.ip_private || 'No disponible' }}
                </div>
              </div>

              <div class="bg-slate-50 dark:bg-slate-800/60 p-3 rounded-xl border border-slate-200 dark:border-slate-700/60">
                <div class="text-[11px] text-slate-500 dark:text-slate-400 font-medium mb-1 flex items-center gap-1.5">
                  <span class="w-2 h-2 rounded-full bg-emerald-500"></span>
                  IP Pública (Router / WAN)
                </div>
                <div class="font-mono text-sm text-[#1976d2] dark:text-blue-400 font-semibold">
                  {{ selectedTerminalForModal.system.ip_public || 'No disponible' }}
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
                  v-for="(proc, index) in selectedTerminalForModal.system.top_ram_processes || []" 
                  :key="'ram_' + index"
                  class="flex items-center justify-between text-xs bg-slate-50 dark:bg-slate-950/60 px-3 py-2 rounded-lg border border-slate-200 dark:border-slate-800"
                >
                  <span class="font-mono text-slate-700 dark:text-slate-300">{{ proc.name }}</span>
                  <span class="text-[#1976d2] dark:text-blue-400 font-semibold">{{ proc.ram_mb }} MB</span>
                </div>
                <p v-if="!selectedTerminalForModal.system.top_ram_processes?.length" class="text-xs text-slate-400 italic">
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
                  v-for="(proc, index) in selectedTerminalForModal.system.top_cpu_processes || []" 
                  :key="'cpu_' + index"
                  class="flex items-center justify-between text-xs bg-slate-50 dark:bg-slate-950/60 px-3 py-2 rounded-lg border border-slate-200 dark:border-slate-800"
                >
                  <span class="font-mono text-slate-700 dark:text-slate-300">{{ proc.name }}</span>
                  <span class="text-amber-600 dark:text-amber-400 font-semibold">{{ proc.cpu_seconds }} s</span>
                </div>
                <p v-if="!selectedTerminalForModal.system.top_cpu_processes?.length" class="text-xs text-slate-400 italic">
                  Sin datos de procesos en este reporte.
                </p>
              </div>
            </div>

            <!-- Pie del modal -->
            <div class="mt-6 pt-4 border-t border-slate-200 dark:border-slate-800 text-right">
              <button 
                @click="selectedTerminalForModal = null"
                class="px-4 py-2 bg-slate-100 hover:bg-slate-200 dark:bg-slate-800 dark:hover:bg-slate-700 text-slate-700 dark:text-slate-200 rounded-lg text-xs font-semibold transition-colors"
              >
                Cerrar
              </button>
            </div>
          </div>
        </div>
      </transition>
    </Teleport>
  </div>
</template>