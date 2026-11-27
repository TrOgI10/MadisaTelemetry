import type { Delegation } from '../types/telemetry';

export const DELEGATION_CODES: readonly Delegation[] = ['BCN', 'PMI', 'IBZ', 'MAD', 'MAH'] as const;

export const DELEGATION_FILTER_OPTIONS: readonly ('TODAS' | Delegation)[] = [
  'TODAS',
  'BCN',
  'PMI',
  'IBZ',
  'MAD',
  'MAH'
] as const;

export const DELEGATION_LABELS: Record<Delegation, string> = {
  BCN: 'Barcelona',
  PMI: 'Palma',
  IBZ: 'Ibiza',
  MAD: 'Madrid',
  MAH: 'Menorca'
};

const DELEGATION_ALIASES: Record<string, Delegation> = {
  BCN: 'BCN',
  BARCELONA: 'BCN',
  PMI: 'PMI',
  PALMA: 'PMI',
  'PALMA DE MALLORCA': 'PMI',
  MALLORCA: 'PMI',
  IBZ: 'IBZ',
  IBIZA: 'IBZ',
  EIVISSA: 'IBZ',
  MAD: 'MAD',
  MADRID: 'MAD',
  MAH: 'MAH',
  MENORCA: 'MAH',
  MAHON: 'MAH',
  'MAHÓN': 'MAH',
  MAO: 'MAH',
  'MAÓ': 'MAH'
};

export function normalizeDelegation(raw?: string | null): Delegation | string {
  if (!raw || typeof raw !== 'string') return 'PMI';
  const cleaned = raw.trim().toUpperCase();
  if (!cleaned) return 'PMI';
  return DELEGATION_ALIASES[cleaned] ?? cleaned;
}

export function getDelegationLabel(raw?: string | null): string {
  const code = normalizeDelegation(raw);
  return DELEGATION_LABELS[code as Delegation] ?? code;
}
