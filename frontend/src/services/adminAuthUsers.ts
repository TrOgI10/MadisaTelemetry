import { deleteApp, initializeApp, type FirebaseApp } from 'firebase/app';
import { createUserWithEmailAndPassword, getAuth, sendPasswordResetEmail, signOut } from 'firebase/auth';
import { doc, serverTimestamp, setDoc } from 'firebase/firestore';
import { auth, db, firebaseConfig } from '../firebase';
import type { UserRole } from '../types/telemetry';

export interface CreateAuthUserInput {
  email: string;
  password: string;
  displayName?: string;
  role: UserRole;
  createdByUid: string;
}

export async function createAuthUserFromAdmin(input: CreateAuthUserInput): Promise<{ uid: string; email: string }> {
  const cleanEmail = input.email.trim().toLowerCase();
  const cleanName = (input.displayName || '').trim();
  const appName = `madisa-admin-create-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;

  let secondaryApp: FirebaseApp | null = null;
  try {
    secondaryApp = initializeApp(firebaseConfig, appName);
    const secondaryAuth = getAuth(secondaryApp);
    const credential = await createUserWithEmailAndPassword(secondaryAuth, cleanEmail, input.password);
    const uid = credential.user.uid;

    await setDoc(doc(db, 'users', uid), {
      email: credential.user.email || cleanEmail,
      display_name: cleanName,
      role: input.role,
      disabled: false,
      created_at: serverTimestamp(),
      updated_at: serverTimestamp(),
      updated_by: input.createdByUid
    });

    await signOut(secondaryAuth).catch(() => {});
    return { uid, email: credential.user.email || cleanEmail };
  } finally {
    if (secondaryApp) {
      await deleteApp(secondaryApp).catch(() => {});
    }
  }
}

export async function sendUserPasswordReset(email: string): Promise<void> {
  await sendPasswordResetEmail(auth, email.trim());
}
