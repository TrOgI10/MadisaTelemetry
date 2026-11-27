import { ref, computed, onUnmounted } from 'vue';
import { doc, onSnapshot, serverTimestamp, setDoc, type Unsubscribe } from 'firebase/firestore';
import type { User } from 'firebase/auth';
import { db } from '../firebase';
import type { UserRole } from '../types/telemetry';
import { getDefaultRoleForUid } from '../utils/userManagement';

export function normalizeUserRole(raw: unknown): UserRole {
  if (typeof raw === 'string' && raw.trim().toUpperCase() === 'ADMIN') {
    return 'ADMIN';
  }
  return 'USER';
}

export function useUserRole() {
  const userRole = ref<UserRole>('USER');
  const isDisabled = ref(false);
  const roleLoading = ref(false);
  const claimIsAdmin = ref(false);
  let unsubscribeRoleDoc: Unsubscribe | null = null;
  let bootstrapAttemptedForUid = '';

  const isAdmin = computed(() => !isDisabled.value && (userRole.value === 'ADMIN' || claimIsAdmin.value));

  function stopRoleListener() {
    if (unsubscribeRoleDoc) {
      unsubscribeRoleDoc();
      unsubscribeRoleDoc = null;
    }
    userRole.value = 'USER';
    isDisabled.value = false;
    claimIsAdmin.value = false;
    roleLoading.value = false;
    bootstrapAttemptedForUid = '';
  }

  async function ensureOwnProfileDoc(user: User) {
    if (bootstrapAttemptedForUid === user.uid) return;
    bootstrapAttemptedForUid = user.uid;
    const defaultRole = getDefaultRoleForUid(user.uid);
    try {
      await setDoc(doc(db, 'users', user.uid), {
        email: user.email || '',
        role: defaultRole,
        disabled: false,
        created_at: serverTimestamp(),
        updated_at: serverTimestamp(),
        updated_by: user.uid
      });
    } catch {
      // Si el documento ya existe o reglas lo impiden, mantenemos el fallback seguro
    }
  }

  async function startRoleListener(user: User | null) {
    stopRoleListener();
    if (!user) return;

    roleLoading.value = true;

    try {
      const tokenResult = await user.getIdTokenResult();
      claimIsAdmin.value = normalizeUserRole(tokenResult?.claims?.role) === 'ADMIN';
    } catch {
      claimIsAdmin.value = false;
    }

    const userDocRef = doc(db, 'users', user.uid);
    unsubscribeRoleDoc = onSnapshot(
      userDocRef,
      (snap) => {
        if (snap.exists()) {
          const data = snap.data();
          isDisabled.value = data?.disabled === true;
          userRole.value = isDisabled.value ? 'USER' : normalizeUserRole(data?.role);
        } else {
          isDisabled.value = false;
          userRole.value = claimIsAdmin.value ? 'ADMIN' : getDefaultRoleForUid(user.uid);
          void ensureOwnProfileDoc(user);
        }
        roleLoading.value = false;
      },
      () => {
        isDisabled.value = false;
        userRole.value = claimIsAdmin.value ? 'ADMIN' : 'USER';
        roleLoading.value = false;
      }
    );
  }

  onUnmounted(() => {
    stopRoleListener();
  });

  return {
    userRole: computed<UserRole>(() => (isAdmin.value ? 'ADMIN' : 'USER')),
    isAdmin,
    isDisabled,
    roleLoading,
    startRoleListener,
    stopRoleListener
  };
}
