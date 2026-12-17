import type { HealthStatus, TerminalTelemetry } from '../types/telemetry';
import { normalizeDelegation } from './delegations';

export interface ClientTerminalGroup {
  key: string;
  displayName: string;
  terminals: TerminalTelemetry[];
  isMultiTerminal: boolean;
  worstStatus: HealthStatus;
  hasOffline: boolean;
  hasClockSkew: boolean;
  delegations: string[];
}

/**
 * Normaliza el nombre de cliente únicamente recortando espacios extremos y pasando a minúsculas.
 * Garantiza comparación por igualdad exacta (===), nunca por subcadena.
 */
export function normalizeExactClientKey(rawClientName?: string | null): string {
  if (!rawClientName) return '';
  return rawClientName.trim().toLowerCase();
}

/**
 * Comprueba coincidencia exacta entre dos nombres de cliente (ej. "Social" !== "Social Night Club").
 */
export function isExactClientMatch(a?: string | null, b?: string | null): boolean {
  const keyA = normalizeExactClientKey(a);
  const keyB = normalizeExactClientKey(b);
  return keyA.length > 0 && keyA === keyB;
}

function resolveWorstStatus(terminals: TerminalTelemetry[]): HealthStatus {
  if (terminals.some((t) => t.isOffline || t.status === 'red')) return 'red';
  if (terminals.some((t) => t.status === 'amber')) return 'amber';
  return 'green';
}

/**
 * Agrupa terminales por coincidencia exacta del nombre de cliente (`client_id`).
 * Dos clientes distintos como "Social" y "Social Night Club" nunca se mezclan.
 */
export function groupTerminalsByExactClient(terminals: TerminalTelemetry[]): ClientTerminalGroup[] {
  const buckets = new Map<string, TerminalTelemetry[]>();

  terminals.forEach((terminal, idx) => {
    const exactKey = normalizeExactClientKey(terminal.client_id);
    const bucketKey = exactKey || `__unnamed_${terminal.id || terminal.terminal_id || idx}`;
    const existing = buckets.get(bucketKey);
    if (existing) {
      existing.push(terminal);
    } else {
      buckets.set(bucketKey, [terminal]);
    }
  });

  const groups: ClientTerminalGroup[] = [];

  for (const [key, list] of buckets.entries()) {
    const sortedTerminals = [...list].sort((a, b) => {
      const hostCmp = (a.terminal_id || '').localeCompare(b.terminal_id || '', 'es', { sensitivity: 'base' });
      if (hostCmp !== 0) return hostCmp;
      return (a.client_name || '').localeCompare(b.client_name || '', 'es', { sensitivity: 'base' });
    });

    const displayName = (sortedTerminals[0]?.client_id || '').trim() || 'Sin nombre';
    const delegations = Array.from(
      new Set(sortedTerminals.map((t) => normalizeDelegation(t.delegation)))
    );

    groups.push({
      key,
      displayName,
      terminals: sortedTerminals,
      isMultiTerminal: sortedTerminals.length > 1,
      worstStatus: resolveWorstStatus(sortedTerminals),
      hasOffline: sortedTerminals.some((t) => Boolean(t.isOffline)),
      hasClockSkew: sortedTerminals.some((t) => Boolean(t.hasClockSkew)),
      delegations
    });
  }

  return groups.sort((a, b) =>
    a.displayName.localeCompare(b.displayName, 'es', { sensitivity: 'base' })
  );
}
