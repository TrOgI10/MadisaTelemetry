<script setup lang="ts">
import { ref, computed, watch, onMounted, onUnmounted } from 'vue';
import {
  collection,
  deleteDoc,
  doc,
  onSnapshot,
  setDoc,
  serverTimestamp,
  type Unsubscribe
} from 'firebase/firestore';
import { db } from '../firebase';
import type { TerminalTelemetry, UserProfile, UserRole } from '../types/telemetry';
import { DELEGATION_FILTER_OPTIONS, normalizeDelegation } from '../utils/delegations';
import { findDuplicateGroups } from '../utils/deduplication';
import { formatReportDateTime } from '../utils/telemetryEvaluation';
import { INITIAL_AUTH_DIRECTORY } from '../utils/userManagement';
import { createAuthUserFromAdmin, sendUserPasswordReset } from '../services/adminAuthUsers';

type AdminTab = 'devices' | 'duplicates' | 'roles';

const props = defineProps<{
  isAdmin: boolean;
  currentUserUid: string;
  terminals: TerminalTelemetry[];
  initialTab?: AdminTab;
}>();

const emit = defineEmits<{
  (e: 'request-delete', terminal: TerminalTelemetry): void;
  (e: 'request-consolidate', payload: { duplicate: TerminalTelemetry; primary: TerminalTelemetry }): void;
  (e: 'select-terminal', terminal: TerminalTelemetry): void;
  (e: 'tab-change', tab: AdminTab): void;
}>();

const activeTab = ref<AdminTab>(props.initialTab || 'devices');
const adminSearch = ref('');
const adminDelegation = ref('TODAS');

watch(
  () => props.initialTab,
  (tab) => {
    if (tab && tab !== activeTab.value) {
      activeTab.value = tab;
    }
  }
);

function selectTab(tab: AdminTab) {
  activeTab.value = tab;
  closeUserMenu();
  emit('tab-change', tab);
}

// Gestión de usuarios y roles (solo ADMIN)
const usersList = ref<UserProfile[]>([]);
const usersError = ref('');
const roleFeedback = ref('');
const savingRole = ref(false);
const showManualUidForm = ref(false);
const openUserMenuUid = ref<string | null>(null);
const userToDelete = ref<UserProfile | null>(null);
const deleteUserConfirmed = ref(false);
const deletingUser = ref(false);
const deleteUserError = ref('');

function toggleUserMenu(uid: string) {
  openUserMenuUid.value = openUserMenuUid.value === uid ? null : uid;
}

function closeUserMenu() {
  openUserMenuUid.value = null;
}

function handleDocumentKeydown(e: KeyboardEvent) {
  if (e.key === 'Escape') {
    closeUserMenu();
    cancelDeleteUser();
  }
}

onMounted(() => {
  document.addEventListener('click', closeUserMenu);
  document.addEventListener('keydown', handleDocumentKeydown);
});

// Crear usuario nuevo directo en Firebase Authentication + Firestore
const createEmail = ref('');
const createPassword = ref('');
const createDisplayName = ref('');
const createRole = ref<UserRole>('USER');
const creatingUser = ref(false);

// Vinculación manual por UID (avanzado)
const newUserUid = ref('');
const newUserEmail = ref('');
const newUserRole = ref<UserRole>('USER');

let unsubscribeUsers: Unsubscribe | null = null;
let directorySeedAttempted = false;
const SEED_STORAGE_KEY = 'madisa_v2_auth_directory_seeded';

function stopUsersListener() {
  if (unsubscribeUsers) {
    unsubscribeUsers();
    unsubscribeUsers = null;
  }
  usersList.value = [];
  directorySeedAttempted = false;
}

async function seedMissingInitialUsers(existingUids: Set<string>, force = false) {
  const missing = INITIAL_AUTH_DIRECTORY.filter((entry) => !existingUids.has(entry.uid));
  if (missing.length === 0) {
    localStorage.setItem(SEED_STORAGE_KEY, '1');
    return 0;
  }
  if (!force && localStorage.getItem(SEED_STORAGE_KEY) === '1') {
    return 0;
  }
  let createdCount = 0;
  for (const entry of missing) {
    await setDoc(doc(db, 'users', entry.uid), {
      email: entry.email,
      role: entry.role,
      disabled: false,
      created_at: serverTimestamp(),
      updated_at: serverTimestamp(),
      updated_by: props.currentUserUid
    });
    createdCount++;
  }
  localStorage.setItem(SEED_STORAGE_KEY, '1');
  return createdCount;
}

watch(
  () => props.isAdmin,
  (admin) => {
    stopUsersListener();
    if (!admin) return;
    usersError.value = '';
    unsubscribeUsers = onSnapshot(
      collection(db, 'users'),
      (snap) => {
        const existingUids = new Set(snap.docs.map((d) => d.id));
        usersList.value = snap.docs
          .map((d) => {
            const data = d.data();
            return {
              uid: d.id,
              email: String(data.email || ''),
              display_name: data.display_name ? String(data.display_name) : '',
              role: (String(data.role || '').toUpperCase() === 'ADMIN' ? 'ADMIN' : 'USER') as UserRole,
              disabled: data.disabled === true,
              updated_at: data.updated_at
            };
          })
          .sort((a, b) => a.email.localeCompare(b.email));

        if (!directorySeedAttempted) {
          directorySeedAttempted = true;
          void seedMissingInitialUsers(existingUids, false).catch(() => {});
        }
      },
      (err) => {
        usersError.value = `No se pudieron cargar los usuarios (${err.code || err.message}).`;
      }
    );
  },
  { immediate: true }
);

onUnmounted(() => {
  stopUsersListener();
  document.removeEventListener('click', closeUserMenu);
  document.removeEventListener('keydown', handleDocumentKeydown);
});

const filteredDevices = computed(() => {
  const q = adminSearch.value.trim().toLowerCase();
  return [...props.terminals]
    .filter((t) => {
      const del = normalizeDelegation(t.delegation);
      if (adminDelegation.value !== 'TODAS' && del !== adminDelegation.value) return false;
      if (!q) return true;
      return (
        (t.client_id && t.client_id.toLowerCase().includes(q)) ||
        (t.client_name && t.client_name.toLowerCase().includes(q)) ||
        (t.terminal_id && t.terminal_id.toLowerCase().includes(q)) ||
        (t.id && t.id.toLowerCase().includes(q)) ||
        (t.device_id && t.device_id.toLowerCase().includes(q))
      );
    })
    .sort((a, b) => (a.client_id || '').localeCompare(b.client_id || ''));
});

const duplicateGroups = computed(() => findDuplicateGroups(props.terminals));

const v2DevicesCount = computed(() => {
  return props.terminals.filter((t) => Boolean(t.device_id)).length;
});

async function handleSaveUserRole(
  uid: string,
  email: string,
  role: UserRole,
  disabled: boolean = false,
  displayName?: string
) {
  if (!props.isAdmin) return;
  const cleanUid = uid.trim();
  const cleanEmail = email.trim();
  if (!cleanUid || cleanUid.includes('/')) {
    usersError.value = 'El UID de Firebase Auth es obligatorio y no puede contener "/".';
    return;
  }
  savingRole.value = true;
  usersError.value = '';
  roleFeedback.value = '';
  try {
    const payload: Record<string, unknown> = {
      email: cleanEmail,
      role,
      disabled,
      updated_at: serverTimestamp(),
      updated_by: props.currentUserUid
    };
    if (displayName !== undefined) {
      payload.display_name = displayName.trim();
    }
    await setDoc(doc(db, 'users', cleanUid), payload, { merge: true });
    roleFeedback.value = `Permisos actualizados para ${cleanEmail || cleanUid} (${disabled ? 'Inhabilitado / Bloqueado' : role}).`;
  } catch (err: any) {
    usersError.value = err?.message || 'Error guardando usuario en Firestore.';
  } finally {
    savingRole.value = false;
  }
}

async function handleToggleUserDisabled(user: UserProfile) {
  if (!props.isAdmin || user.uid === props.currentUserUid) return;
  const nextDisabled = !Boolean(user.disabled);
  await handleSaveUserRole(user.uid, user.email, user.role, nextDisabled);
}

function requestDeleteUser(user: UserProfile) {
  if (!props.isAdmin || user.uid === props.currentUserUid) return;
  closeUserMenu();
  deleteUserError.value = '';
  deleteUserConfirmed.value = false;
  userToDelete.value = user;
}

function cancelDeleteUser() {
  if (deletingUser.value) return;
  userToDelete.value = null;
  deleteUserConfirmed.value = false;
  deleteUserError.value = '';
}

async function confirmDeleteUser() {
  const target = userToDelete.value;
  if (!props.isAdmin || !target || target.uid === props.currentUserUid || !deleteUserConfirmed.value || deletingUser.value) {
    return;
  }
  deletingUser.value = true;
  deleteUserError.value = '';
  usersError.value = '';
  roleFeedback.value = '';
  try {
    await deleteDoc(doc(db, 'users', target.uid));
    roleFeedback.value = `Usuario ${target.email || target.uid} eliminado de Firestore. Recuerda eliminar también su cuenta en Firebase Console → Authentication si procede.`;
    userToDelete.value = null;
    deleteUserConfirmed.value = false;
  } catch (err: any) {
    deleteUserError.value = err?.message || 'No se pudo eliminar el usuario en Firestore.';
  } finally {
    deletingUser.value = false;
  }
}

async function handleCreateAuthUser() {
  if (!props.isAdmin) return;
  usersError.value = '';
  roleFeedback.value = '';

  const email = createEmail.value.trim().toLowerCase();
  const password = createPassword.value;
  if (!email || !email.includes('@')) {
    usersError.value = 'Introduce un correo electrónico válido.';
    return;
  }
  if (password.length < 6) {
    usersError.value = 'La contraseña inicial debe tener al menos 6 caracteres.';
    return;
  }

  creatingUser.value = true;
  try {
    const created = await createAuthUserFromAdmin({
      email,
      password,
      displayName: createDisplayName.value,
      role: createRole.value,
      createdByUid: props.currentUserUid
    });
    roleFeedback.value = `Usuario ${created.email} creado en Authentication con rol ${createRole.value}.`;
    createEmail.value = '';
    createPassword.value = '';
    createDisplayName.value = '';
    createRole.value = 'USER';
  } catch (err: any) {
    const code = err?.code || '';
    if (code === 'auth/email-already-in-use') {
      usersError.value = 'Ese correo ya existe en Firebase Authentication. Si no aparece en la lista, pulsa "Sincronizar cuentas" o pídele iniciar sesión una vez.';
    } else if (code === 'auth/weak-password') {
      usersError.value = 'La contraseña es demasiado débil (mínimo 6 caracteres).';
    } else if (code === 'auth/invalid-email') {
      usersError.value = 'El formato del correo electrónico no es válido.';
    } else {
      usersError.value = err?.message || 'No se pudo crear el usuario.';
    }
  } finally {
    creatingUser.value = false;
  }
}

async function handleSendPasswordReset(email: string) {
  if (!props.isAdmin || !email) return;
  usersError.value = '';
  roleFeedback.value = '';
  savingRole.value = true;
  try {
    await sendUserPasswordReset(email);
    roleFeedback.value = `Correo de restablecimiento de contraseña enviado a ${email}.`;
  } catch (err: any) {
    usersError.value = err?.message || `No se pudo enviar el correo a ${email}.`;
  } finally {
    savingRole.value = false;
  }
}

async function handleSyncInitialDirectory() {
  if (!props.isAdmin) return;
  usersError.value = '';
  roleFeedback.value = '';
  savingRole.value = true;
  try {
    const existingUids = new Set(usersList.value.map((u) => u.uid));
    const count = await seedMissingInitialUsers(existingUids, true);
    roleFeedback.value = count > 0
      ? `Sincronizadas ${count} cuentas faltantes del directorio inicial.`
      : 'Todas las cuentas iniciales de Authentication ya están registradas.';
  } catch (err: any) {
    usersError.value = err?.message || 'Error al sincronizar el directorio inicial.';
  } finally {
    savingRole.value = false;
  }
}

async function handleAddUserRole() {
  if (!newUserUid.value.trim()) {
    usersError.value = 'Introduce el UID del usuario de Firebase Authentication.';
    return;
  }
  await handleSaveUserRole(newUserUid.value, newUserEmail.value, newUserRole.value, false);
  if (!usersError.value) {
    newUserUid.value = '';
    newUserEmail.value = '';
    newUserRole.value = 'USER';
  }
}
</script>

<template>
  <!-- Guardia estricta de rol ADMIN -->
  <section
    v-if="!isAdmin"
    class="bg-white dark:bg-slate-900 border border-rose-200 dark:border-rose-900/60 rounded-2xl p-8 text-center shadow-sm"
  >
    <h2 class="text-base font-bold text-rose-700 dark:text-rose-400">Acceso Restringido</h2>
    <p class="text-xs text-slate-500 dark:text-slate-400 mt-1">
      Tu cuenta tiene rol <strong>USER</strong> (solo consulta). Esta sección está reservada a usuarios <strong>ADMIN</strong>.
    </p>
  </section>

  <section v-else class="space-y-6">
    <!-- Cabecera del Panel de Control / Configuración -->
    <div class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl p-5 shadow-sm">
      <div class="flex flex-col md:flex-row md:items-center justify-between gap-4">
        <div>
          <div class="flex items-center gap-2">
            <h2 class="text-lg font-bold text-slate-900 dark:text-white">
              {{ activeTab === 'roles' ? 'Configuración de Usuarios y Permisos' : 'Panel de Control v2' }}
            </h2>
            <span class="text-[10px] font-bold uppercase tracking-wider px-2 py-0.5 rounded bg-purple-100 dark:bg-purple-950/60 text-purple-700 dark:text-purple-300 border border-purple-200 dark:border-purple-800">
              ADMIN
            </span>
          </div>
          <p class="text-xs text-slate-500 dark:text-slate-400 mt-1">
            {{
              activeTab === 'roles'
                ? 'Alta de usuarios, roles, inhabilitación y baja de registros.'
                : 'Administración de equipos en Firestore, consolidación de duplicados y control de permisos.'
            }}
          </p>
        </div>

        <div class="flex items-center gap-3 text-xs">
          <div class="px-3 py-2 rounded-xl bg-slate-50 dark:bg-slate-800/70 border border-slate-200 dark:border-slate-700">
            <span class="text-slate-400 block text-[10px] uppercase">Equipos</span>
            <strong class="text-sm text-slate-900 dark:text-white">{{ terminals.length }}</strong>
          </div>
          <div class="px-3 py-2 rounded-xl bg-slate-50 dark:bg-slate-800/70 border border-slate-200 dark:border-slate-700">
            <span class="text-slate-400 block text-[10px] uppercase">Con device_id v2</span>
            <strong class="text-sm text-emerald-600 dark:text-emerald-400">{{ v2DevicesCount }}</strong>
          </div>
          <div class="px-3 py-2 rounded-xl bg-slate-50 dark:bg-slate-800/70 border border-slate-200 dark:border-slate-700">
            <span class="text-slate-400 block text-[10px] uppercase">Posibles duplicados</span>
            <strong :class="duplicateGroups.length > 0 ? 'text-amber-600 dark:text-amber-400' : 'text-slate-900 dark:text-white'" class="text-sm">
              {{ duplicateGroups.length }}
            </strong>
          </div>
        </div>
      </div>

      <!-- Subpestañas -->
      <div class="flex flex-wrap items-center gap-2 mt-5 pt-4 border-t border-slate-200 dark:border-slate-800">
        <button
          type="button"
          @click="selectTab('devices')"
          :class="[
            'px-3.5 py-2 rounded-xl text-xs font-semibold border transition-colors cursor-pointer',
            activeTab === 'devices'
              ? 'bg-[#1976d2] text-white border-[#1976d2]'
              : 'bg-slate-50 dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'
          ]"
        >
          Equipos y Borrado ({{ terminals.length }})
        </button>
        <button
          type="button"
          @click="selectTab('duplicates')"
          :class="[
            'px-3.5 py-2 rounded-xl text-xs font-semibold border transition-colors cursor-pointer',
            activeTab === 'duplicates'
              ? 'bg-[#1976d2] text-white border-[#1976d2]'
              : 'bg-slate-50 dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'
          ]"
        >
          Duplicados Detectados ({{ duplicateGroups.length }})
        </button>
        <button
          type="button"
          @click="selectTab('roles')"
          :class="[
            'px-3.5 py-2 rounded-xl text-xs font-semibold border transition-colors cursor-pointer',
            activeTab === 'roles'
              ? 'bg-[#1976d2] text-white border-[#1976d2]'
              : 'bg-slate-50 dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'
          ]"
        >
          Usuarios y Configuración ({{ usersList.length }})
        </button>
      </div>
    </div>

    <!-- TAB 1: EQUIPOS Y ELIMINACIÓN -->
    <div v-if="activeTab === 'devices'" class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl shadow-sm overflow-hidden">
      <div class="p-4 border-b border-slate-200 dark:border-slate-800 flex flex-col sm:flex-row gap-3 justify-between">
        <input
          v-model="adminSearch"
          type="text"
          placeholder="Filtrar por cliente, hostname, device_id..."
          class="w-full sm:max-w-sm bg-slate-50 dark:bg-slate-950 border border-slate-300 dark:border-slate-700 text-xs rounded-xl px-3.5 py-2.5 text-slate-900 dark:text-white focus:outline-none focus:border-[#1976d2]"
        />
        <div class="flex items-center gap-1.5 overflow-x-auto no-scrollbar">
          <button
            v-for="del in DELEGATION_FILTER_OPTIONS"
            :key="del"
            type="button"
            @click="adminDelegation = del"
            :class="[
              'px-2.5 py-1.5 rounded-lg text-[11px] font-semibold border cursor-pointer whitespace-nowrap',
              adminDelegation === del
                ? 'bg-[#1976d2] text-white border-[#1976d2]'
                : 'bg-white dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'
            ]"
          >
            {{ del }}
          </button>
        </div>
      </div>

      <div v-if="filteredDevices.length === 0" class="py-10 text-center text-xs text-slate-400">
        No hay equipos que coincidan con el filtro.
      </div>

      <div v-else class="overflow-x-auto">
        <table class="w-full text-left text-xs">
          <thead class="bg-slate-50 dark:bg-slate-800/60 text-[11px] uppercase text-slate-500 dark:text-slate-400 border-b border-slate-200 dark:border-slate-800">
            <tr>
              <th class="px-4 py-3">Cliente</th>
              <th class="px-4 py-3">Hostname / Terminal</th>
              <th class="px-4 py-3">Delegación</th>
              <th class="px-4 py-3">Doc ID / Device ID</th>
              <th class="px-4 py-3">Último Reporte</th>
              <th class="px-4 py-3 text-right">Acciones</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-slate-100 dark:divide-slate-800">
            <tr v-for="t in filteredDevices" :key="t.id || t.terminal_id" class="hover:bg-slate-50 dark:hover:bg-slate-800/30">
              <td class="px-4 py-3">
                <div class="font-bold text-slate-900 dark:text-white">{{ t.client_id }}</div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400">{{ t.client_name }}</div>
              </td>
              <td class="px-4 py-3 font-mono font-semibold text-[#1976d2] dark:text-blue-400">
                {{ t.terminal_id }}
              </td>
              <td class="px-4 py-3">
                <span class="px-2 py-0.5 rounded text-[10px] font-bold bg-blue-50 dark:bg-blue-950/60 text-[#1976d2] dark:text-blue-300 border border-blue-200/70 dark:border-blue-800">
                  {{ normalizeDelegation(t.delegation) }}
                </span>
              </td>
              <td class="px-4 py-3 font-mono text-[11px] text-slate-500 dark:text-slate-400">
                <div class="truncate max-w-[180px]" :title="t.id">{{ t.id }}</div>
                <span v-if="t.device_id" class="text-[10px] text-emerald-600 dark:text-emerald-400">v2 {{ t.agent_version || '' }}</span>
                <span v-else class="text-[10px] text-amber-600 dark:text-amber-400">heredado v1</span>
              </td>
              <td class="px-4 py-3 font-mono text-[11px] text-slate-500 dark:text-slate-400">
                {{ formatReportDateTime(t.timestamp ?? t.last_seen) }}
              </td>
              <td class="px-4 py-3 text-right space-x-2 whitespace-nowrap">
                <button
                  type="button"
                  @click="emit('select-terminal', t)"
                  class="px-2.5 py-1.5 rounded-lg bg-slate-100 hover:bg-slate-200 dark:bg-slate-800 dark:hover:bg-slate-700 text-slate-700 dark:text-slate-200 font-semibold cursor-pointer"
                >
                  Ver
                </button>
                <button
                  type="button"
                  @click="emit('request-delete', t)"
                  class="px-2.5 py-1.5 rounded-lg bg-rose-50 hover:bg-rose-100 dark:bg-rose-950/50 dark:hover:bg-rose-950 text-rose-700 dark:text-rose-300 border border-rose-200 dark:border-rose-800 font-semibold cursor-pointer"
                >
                  Eliminar
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <!-- TAB 2: DUPLICADOS DETECTADOS -->
    <div v-else-if="activeTab === 'duplicates'" class="space-y-4">
      <div
        v-if="duplicateGroups.length === 0"
        class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl p-8 text-center text-xs text-slate-500 dark:text-slate-400"
      >
        No se han detectado registros duplicados en Firestore.
      </div>

      <div
        v-for="group in duplicateGroups"
        :key="group.key"
        class="bg-white dark:bg-slate-900 border border-amber-200 dark:border-amber-900/60 rounded-2xl p-5 shadow-sm space-y-3"
      >
        <div class="flex items-center justify-between gap-2 flex-wrap">
          <div class="text-xs font-bold text-amber-800 dark:text-amber-300">
            ⚠️ {{ group.reason }}
          </div>
          <span
            class="text-[10px] font-bold uppercase px-2 py-0.5 rounded border"
            :class="group.confidence === 'high'
              ? 'bg-rose-50 dark:bg-rose-950/40 text-rose-700 dark:text-rose-300 border-rose-200 dark:border-rose-800'
              : 'bg-amber-50 dark:bg-amber-950/40 text-amber-700 dark:text-amber-300 border-amber-200 dark:border-amber-800'"
          >
            Confianza {{ group.confidence === 'high' ? 'Alta' : 'Media' }}
          </span>
        </div>

        <div class="grid grid-cols-1 md:grid-cols-2 gap-3 text-xs">
          <!-- Registro principal recomendado -->
          <div class="p-3.5 rounded-xl bg-emerald-50/50 dark:bg-emerald-950/20 border border-emerald-200 dark:border-emerald-900/60">
            <span class="text-[10px] font-bold uppercase text-emerald-700 dark:text-emerald-400">Registro Principal (Conservar)</span>
            <div class="font-bold text-slate-900 dark:text-white mt-1">
              {{ group.primary.client_id }} · {{ group.primary.client_name }}
            </div>
            <div class="font-mono text-[11px] text-slate-600 dark:text-slate-300 mt-0.5">
              Hostname: {{ group.primary.terminal_id }} · {{ normalizeDelegation(group.primary.delegation) }}
            </div>
            <div class="font-mono text-[10px] text-slate-400 mt-0.5 truncate">Doc: {{ group.primary.id }}</div>
            <div class="text-[10px] text-slate-500 mt-1">
              Último reporte: {{ formatReportDateTime(group.primary.timestamp ?? group.primary.last_seen) }}
            </div>
          </div>

          <!-- Candidatos obsoletos a eliminar -->
          <div
            v-for="dup in group.duplicates"
            :key="dup.id"
            class="p-3.5 rounded-xl bg-rose-50/40 dark:bg-rose-950/20 border border-rose-200 dark:border-rose-900/60 flex flex-col justify-between gap-2"
          >
            <div>
              <span class="text-[10px] font-bold uppercase text-rose-700 dark:text-rose-400">Posible Duplicado Obsoleto</span>
              <div class="font-bold text-slate-900 dark:text-white mt-1">
                {{ dup.client_id }} · {{ dup.client_name }}
              </div>
              <div class="font-mono text-[11px] text-slate-600 dark:text-slate-300 mt-0.5">
                Hostname: {{ dup.terminal_id }} · {{ normalizeDelegation(dup.delegation) }}
              </div>
              <div class="font-mono text-[10px] text-slate-400 mt-0.5 truncate">Doc: {{ dup.id }}</div>
              <div class="text-[10px] text-slate-500 mt-1">
                Último reporte: {{ formatReportDateTime(dup.timestamp ?? dup.last_seen) }}
              </div>
            </div>
            <div class="text-right">
              <button
                type="button"
                @click="emit('request-consolidate', { duplicate: dup, primary: group.primary })"
                class="px-3 py-1.5 rounded-lg bg-rose-600 hover:bg-rose-700 text-white text-[11px] font-semibold cursor-pointer"
              >
                Consolidar y eliminar
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>

    <!-- TAB 3: CONFIGURACIÓN DE USUARIOS (SIN FIREBASE CONSOLE) -->
    <div v-else class="bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 rounded-2xl p-5 shadow-sm space-y-5">
      <div class="flex flex-col sm:flex-row sm:items-center justify-between gap-3">
        <div>
          <h3 class="text-sm font-bold text-slate-900 dark:text-white">Gestión de Usuarios</h3>
          <p class="text-xs text-slate-500 dark:text-slate-400 mt-0.5">
            Cuentas, roles, inhabilitación y eliminación.
          </p>
        </div>
        <button
          type="button"
          :disabled="savingRole"
          @click="handleSyncInitialDirectory"
          class="px-3 py-1.5 rounded-lg border border-slate-200 dark:border-slate-700 bg-slate-50 dark:bg-slate-800 hover:bg-slate-100 dark:hover:bg-slate-700 text-[11px] font-semibold text-slate-700 dark:text-slate-200 cursor-pointer self-start sm:self-auto shrink-0 disabled:opacity-50"
        >
          Sincronizar cuentas iniciales
        </button>
      </div>

      <div v-if="usersError" class="p-3 rounded-xl bg-rose-50 dark:bg-rose-950/50 border border-rose-200 dark:border-rose-800 text-rose-700 dark:text-rose-300 text-xs">
        {{ usersError }}
      </div>
      <div v-if="roleFeedback" class="p-3 rounded-xl bg-emerald-50 dark:bg-emerald-950/50 border border-emerald-200 dark:border-emerald-800 text-emerald-700 dark:text-emerald-300 text-xs">
        {{ roleFeedback }}
      </div>

      <!-- Formulario: Alta directa de usuario en Authentication + Firestore sin cerrar sesión -->
      <form
        @submit.prevent="handleCreateAuthUser"
        class="bg-slate-50 dark:bg-slate-950/60 p-4 rounded-xl border border-slate-200 dark:border-slate-800 space-y-3"
      >
        <div class="text-xs font-bold text-slate-800 dark:text-slate-200">
          Crear nuevo usuario
        </div>
        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-5 gap-2.5">
          <input
            v-model="createDisplayName"
            type="text"
            placeholder="Nombre (opcional)"
            class="bg-white dark:bg-slate-900 border border-slate-300 dark:border-slate-700 rounded-lg px-3 py-2 text-xs"
          />
          <input
            v-model="createEmail"
            type="email"
            required
            placeholder="nuevo@madisa.es"
            class="bg-white dark:bg-slate-900 border border-slate-300 dark:border-slate-700 rounded-lg px-3 py-2 text-xs"
          />
          <input
            v-model="createPassword"
            type="password"
            required
            minlength="6"
            placeholder="Contraseña inicial (mín. 6)"
            class="bg-white dark:bg-slate-900 border border-slate-300 dark:border-slate-700 rounded-lg px-3 py-2 text-xs"
          />
          <select
            v-model="createRole"
            class="bg-white dark:bg-slate-900 border border-slate-300 dark:border-slate-700 rounded-lg px-3 py-2 text-xs font-semibold"
          >
            <option value="USER">USER (Solo consulta)</option>
            <option value="ADMIN">ADMIN (Control total)</option>
          </select>
          <button
            type="submit"
            :disabled="creatingUser"
            class="px-4 py-2 rounded-lg bg-[#36618e] hover:opacity-90 text-white text-xs font-semibold cursor-pointer disabled:opacity-50"
          >
            {{ creatingUser ? 'Creando...' : 'Crear usuario' }}
          </button>
        </div>
      </form>

      <!-- Lista de usuarios configurados -->
      <div v-if="usersList.length === 0" class="text-xs text-slate-400 italic py-4 text-center">
        Cargando directorio de usuarios...
      </div>
      <div v-else class="divide-y divide-slate-100 dark:divide-slate-800 border border-slate-200 dark:border-slate-800 rounded-xl">
        <div
          v-for="u in usersList"
          :key="u.uid"
          class="px-4 py-3 flex items-center justify-between gap-3 text-xs first:rounded-t-xl last:rounded-b-xl relative"
          :class="[
            u.disabled ? 'bg-rose-50/40 dark:bg-rose-950/20' : '',
            openUserMenuUid === u.uid ? 'z-40' : 'z-0'
          ]"
        >
          <div class="min-w-0 flex-1">
            <div class="font-semibold text-slate-900 dark:text-white truncate flex items-center gap-1.5 flex-wrap">
              <span class="truncate" :class="u.disabled ? 'text-slate-600 dark:text-slate-300' : ''">{{ u.email || 'Sin correo' }}</span>
              <span v-if="u.display_name" class="text-[11px] font-normal text-slate-500 dark:text-slate-400">({{ u.display_name }})</span>
              <span v-if="u.uid === currentUserUid" class="text-[10px] text-[#1976d2] dark:text-blue-400 font-bold">(Tú)</span>
              <span
                v-if="u.disabled"
                class="text-[10px] font-bold uppercase px-1.5 py-0.5 rounded bg-rose-100 dark:bg-rose-950/80 text-rose-700 dark:text-rose-200 border border-rose-200 dark:border-rose-700"
                title="Usuario inhabilitado / acceso bloqueado"
              >
                Inhabilitado
              </span>
            </div>
            <div class="font-mono text-[10px] text-slate-400 truncate mt-0.5">UID: {{ u.uid }}</div>
          </div>

          <div class="flex items-center gap-2 shrink-0 relative">
            <span
              class="text-[10px] font-bold uppercase px-2 py-0.5 rounded border"
              :class="u.role === 'ADMIN'
                ? 'bg-purple-100 dark:bg-purple-950/60 text-purple-700 dark:text-purple-300 border-purple-200 dark:border-purple-800'
                : 'bg-slate-100 dark:bg-slate-800 text-slate-600 dark:text-slate-300 border-slate-200 dark:border-slate-700'"
            >
              {{ u.role }}
            </span>

            <button
              type="button"
              :disabled="savingRole"
              :aria-expanded="openUserMenuUid === u.uid"
              aria-haspopup="menu"
              @click.stop="toggleUserMenu(u.uid)"
              class="inline-flex items-center gap-1 px-2.5 py-1 rounded-lg border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-800 hover:bg-slate-50 dark:hover:bg-slate-700 text-[11px] font-semibold text-slate-700 dark:text-slate-200 cursor-pointer disabled:opacity-40"
            >
              <span>Acciones</span>
              <svg
                class="w-3.5 h-3.5 transition-transform"
                :class="openUserMenuUid === u.uid ? 'rotate-180' : ''"
                fill="none"
                stroke="currentColor"
                viewBox="0 0 24 24"
                aria-hidden="true"
              >
                <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
              </svg>
            </button>

            <div
              v-if="openUserMenuUid === u.uid"
              role="menu"
              @click.stop
              class="absolute right-0 top-full mt-1.5 w-48 rounded-xl bg-white dark:bg-slate-800 border border-slate-200 dark:border-slate-600 shadow-2xl ring-1 ring-black/5 dark:ring-white/10 z-50 py-1 text-[11px]"
            >
              <button
                type="button"
                role="menuitem"
                :disabled="savingRole || u.uid === currentUserUid"
                @click="() => { closeUserMenu(); void handleSaveUserRole(u.uid, u.email, u.role === 'ADMIN' ? 'USER' : 'ADMIN', Boolean(u.disabled)); }"
                class="w-full text-left px-3 py-2 font-medium text-slate-800 dark:text-slate-100 hover:bg-slate-100 dark:hover:bg-slate-700/80 cursor-pointer disabled:opacity-40 disabled:cursor-not-allowed"
              >
                Cambiar a {{ u.role === 'ADMIN' ? 'USER' : 'ADMIN' }}
              </button>
              <button
                type="button"
                role="menuitem"
                :disabled="savingRole || !u.email"
                @click="() => { closeUserMenu(); void handleSendPasswordReset(u.email); }"
                class="w-full text-left px-3 py-2 font-medium text-slate-800 dark:text-slate-100 hover:bg-slate-100 dark:hover:bg-slate-700/80 cursor-pointer disabled:opacity-40 disabled:cursor-not-allowed"
              >
                Restablecer clave
              </button>
              <div class="my-1 border-t border-slate-200 dark:border-slate-700"></div>
              <button
                type="button"
                role="menuitem"
                :disabled="savingRole || deletingUser || u.uid === currentUserUid"
                @click="() => { closeUserMenu(); void handleToggleUserDisabled(u); }"
                class="w-full text-left px-3 py-2 font-semibold cursor-pointer disabled:opacity-40 disabled:cursor-not-allowed"
                :class="u.disabled
                  ? 'text-emerald-700 dark:text-emerald-300 hover:bg-emerald-50 dark:hover:bg-emerald-950/60'
                  : 'text-rose-700 dark:text-rose-300 hover:bg-rose-50 dark:hover:bg-rose-950/60'"
              >
                {{ u.disabled ? 'Rehabilitar acceso' : 'Inhabilitar / Bloquear' }}
              </button>
              <button
                v-if="isAdmin"
                type="button"
                role="menuitem"
                :disabled="savingRole || deletingUser || u.uid === currentUserUid"
                :title="u.uid === currentUserUid ? 'No puedes eliminar tu propio usuario activo' : 'Eliminar usuario de Firestore'"
                @click="requestDeleteUser(u)"
                class="w-full text-left px-3 py-2 font-semibold text-rose-700 dark:text-rose-300 hover:bg-rose-50 dark:hover:bg-rose-950/60 cursor-pointer disabled:opacity-40 disabled:cursor-not-allowed"
              >
                Eliminar usuario
              </button>
            </div>
          </div>
        </div>
      </div>

      <!-- Opción avanzada colapsable: vincular UID existente manualmente -->
      <div class="pt-2 border-t border-slate-100 dark:border-slate-800">
        <button
          type="button"
          @click="showManualUidForm = !showManualUidForm"
          class="text-[11px] font-semibold text-slate-500 dark:text-slate-400 hover:text-[#1976d2] cursor-pointer"
        >
          {{ showManualUidForm ? '▾ Ocultar vinculación manual por UID' : '▸ Avanzado: vincular manualmente un UID ya existente' }}
        </button>

        <form
          v-if="showManualUidForm"
          @submit.prevent="handleAddUserRole"
          class="mt-3 grid grid-cols-1 sm:grid-cols-4 gap-2.5 bg-slate-50 dark:bg-slate-950/60 p-3.5 rounded-xl border border-slate-200 dark:border-slate-800"
        >
          <input
            v-model="newUserUid"
            type="text"
            placeholder="UID de Firebase Auth"
            class="bg-white dark:bg-slate-900 border border-slate-300 dark:border-slate-700 rounded-lg px-3 py-2 text-xs font-mono"
          />
          <input
            v-model="newUserEmail"
            type="email"
            placeholder="correo@madisa.es"
            class="bg-white dark:bg-slate-900 border border-slate-300 dark:border-slate-700 rounded-lg px-3 py-2 text-xs"
          />
          <select
            v-model="newUserRole"
            class="bg-white dark:bg-slate-900 border border-slate-300 dark:border-slate-700 rounded-lg px-3 py-2 text-xs font-semibold"
          >
            <option value="USER">USER (Solo consulta)</option>
            <option value="ADMIN">ADMIN (Control total)</option>
          </select>
          <button
            type="submit"
            :disabled="savingRole"
            class="px-4 py-2 rounded-lg bg-[#36618e] hover:opacity-90 text-white text-xs font-semibold cursor-pointer disabled:opacity-50"
          >
            Guardar rol
          </button>
        </form>
      </div>
    </div>

    <!-- Modal de confirmación para eliminar usuario (Solo ADMIN) -->
    <Teleport to="body">
      <div
        v-if="userToDelete && isAdmin"
        class="fixed inset-0 z-[60] bg-black/70 backdrop-blur-sm flex items-center justify-center p-4"
        @click.self="cancelDeleteUser"
      >
        <div class="bg-white dark:bg-slate-900 border border-rose-200 dark:border-rose-900/70 rounded-2xl w-full max-w-md p-6 shadow-2xl">
          <div class="flex items-start gap-3">
            <div class="w-10 h-10 rounded-xl bg-rose-100 dark:bg-rose-950/60 text-rose-600 dark:text-rose-400 flex items-center justify-center shrink-0">
              <svg class="w-5 h-5" fill="none" stroke="currentColor" viewBox="0 0 24 24" aria-hidden="true">
                <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 7l-.867 12.142A2 2 0 0116.138 21H7.862a2 2 0 01-1.995-1.858L5 7m5 4v6m4-6v6m1-10V4a1 1 0 00-1-1h-4a1 1 0 00-1 1v3M4 7h16" />
              </svg>
            </div>
            <div>
              <h3 class="text-base font-bold text-slate-900 dark:text-white">
                Eliminar usuario de Firestore
              </h3>
              <p class="text-xs text-slate-500 dark:text-slate-400 mt-1">
                Esta acción eliminará el registro de rol y perfil del usuario en Firestore.
              </p>
            </div>
          </div>

          <div class="mt-4 p-3.5 rounded-xl bg-slate-50 dark:bg-slate-950/70 border border-slate-200 dark:border-slate-800 text-xs space-y-1.5">
            <div class="flex justify-between gap-2">
              <span class="text-slate-500">Correo:</span>
              <span class="font-bold text-slate-900 dark:text-white truncate">{{ userToDelete.email || 'Sin correo' }}</span>
            </div>
            <div v-if="userToDelete.display_name" class="flex justify-between gap-2">
              <span class="text-slate-500">Nombre:</span>
              <span class="font-medium text-slate-700 dark:text-slate-300 truncate">{{ userToDelete.display_name }}</span>
            </div>
            <div class="flex justify-between gap-2">
              <span class="text-slate-500">Rol / Estado:</span>
              <span class="font-semibold text-slate-700 dark:text-slate-300">
                {{ userToDelete.role }}{{ userToDelete.disabled ? ' · Inhabilitado' : '' }}
              </span>
            </div>
            <div class="flex justify-between gap-2">
              <span class="text-slate-500">UID:</span>
              <span class="font-mono text-[11px] text-slate-600 dark:text-slate-400 truncate">{{ userToDelete.uid }}</span>
            </div>
          </div>

          <div class="mt-3 p-3 rounded-xl bg-amber-50 dark:bg-amber-950/40 border border-amber-200 dark:border-amber-800 text-amber-800 dark:text-amber-300 text-[11px]">
            <strong>Aviso sobre Firebase Authentication:</strong> Al no existir un backend con Admin SDK en este proyecto, la cuenta de acceso en Firebase Auth no se borra desde el navegador. Si deseas revocar también sus credenciales de inicio de sesión, elimínala desde <strong>Firebase Console → Authentication</strong> (o inhabilítala antes aquí).
          </div>

          <label class="mt-4 flex items-start gap-2.5 text-xs text-slate-700 dark:text-slate-300 cursor-pointer select-none">
            <input
              v-model="deleteUserConfirmed"
              type="checkbox"
              class="mt-0.5 rounded border-slate-300 text-rose-600 focus:ring-rose-500"
            />
            <span>Confirmo que deseo eliminar el registro de <strong>{{ userToDelete.email || userToDelete.uid }}</strong> de Firestore.</span>
          </label>

          <div v-if="deleteUserError" class="mt-3 p-2.5 rounded-lg bg-rose-50 dark:bg-rose-950/50 border border-rose-200 dark:border-rose-800 text-rose-700 dark:text-rose-300 text-xs">
            {{ deleteUserError }}
          </div>

          <div class="mt-5 flex items-center justify-end gap-2.5">
            <button
              type="button"
              @click="cancelDeleteUser"
              :disabled="deletingUser"
              class="px-4 py-2 rounded-lg text-xs font-semibold bg-slate-100 hover:bg-slate-200 dark:bg-slate-800 dark:hover:bg-slate-700 text-slate-700 dark:text-slate-200 transition-colors cursor-pointer disabled:opacity-50"
            >
              Cancelar
            </button>
            <button
              type="button"
              @click="confirmDeleteUser"
              :disabled="!deleteUserConfirmed || deletingUser"
              class="px-4 py-2 rounded-lg text-xs font-semibold bg-rose-600 hover:bg-rose-700 text-white transition-colors cursor-pointer disabled:opacity-40 disabled:cursor-not-allowed"
            >
              {{ deletingUser ? 'Eliminando...' : 'Eliminar usuario' }}
            </button>
          </div>
        </div>
      </div>
    </Teleport>
  </section>
</template>
