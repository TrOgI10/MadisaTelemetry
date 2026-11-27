import type { UserRole } from '../types/telemetry';

export interface InitialAuthAccount {
  uid: string;
  email: string;
  role: UserRole;
}

export const INITIAL_ADMIN_UIDS: readonly string[] = [
  'MD9Mc4xyLbQOEHPJCggRj78DhRr1', // a.trigo@madisa.es
  'scw1Iyvcd2OhcOVn39B7UFCBPLK2', // jdileo@madisa.es
  'ggTYIsVk1xPDytgX71BeQC8cKPv2'  // jafernandez@madisa.es
] as const;

export const INITIAL_AUTH_DIRECTORY: readonly InitialAuthAccount[] = [
  { uid: 'MD9Mc4xyLbQOEHPJCggRj78DhRr1', email: 'a.trigo@madisa.es', role: 'ADMIN' },
  { uid: 'scw1Iyvcd2OhcOVn39B7UFCBPLK2', email: 'jdileo@madisa.es', role: 'ADMIN' },
  { uid: 'ggTYIsVk1xPDytgX71BeQC8cKPv2', email: 'jafernandez@madisa.es', role: 'ADMIN' },
  { uid: 'ExKCnMOFvsSjPO6q5t1x2HQKO0l2', email: 'acardona@madisa.es', role: 'USER' },
  { uid: 'Wqj0yFnzo5Nf2xB6eHmd1g2LzyR2', email: 'cromeu@madisa.es', role: 'USER' },
  { uid: 'HfHUSlrjhoZIFvpO95DM6j1LW9z1', email: 'gcompany@madisa.es', role: 'USER' },
  { uid: 'h8q69EBvYedqHDh0RlYGa0mRHEl1', email: 'hfernandez@madisa.es', role: 'USER' },
  { uid: 'LnnJ28SifUfIazJOQ6pWDliVnpZ2', email: 'sestarellas@madisa.es', role: 'USER' }
] as const;

export function isInitialAdminUid(uid?: string | null): boolean {
  if (!uid) return false;
  return INITIAL_ADMIN_UIDS.includes(uid.trim());
}

export function getDefaultRoleForUid(uid?: string | null): UserRole {
  return isInitialAdminUid(uid) ? 'ADMIN' : 'USER';
}
