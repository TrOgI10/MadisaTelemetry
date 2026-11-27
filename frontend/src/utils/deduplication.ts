import type { ChangeLogEntry, DatabaseMetrics, TerminalTelemetry } from '../types/telemetry';
import { normalizeDelegation } from './delegations';
import { getTerminalTimestampMs, parseTimestampMs } from './telemetryEvaluation';

export interface DuplicateGroup {
  key: string;
  reason: string;
  confidence: 'high' | 'medium';
  primary: TerminalTelemetry;
  duplicates: TerminalTelemetry[];
}

function getScoreForPrimary(t: TerminalTelemetry): number {
  let score = 0;
  if (t.device_id && t.id === t.device_id) score += 1_000_000_000_000;
  else if (t.device_id) score += 500_000_000_000;
  if (t.agent_version && t.agent_version.startsWith('2.')) score += 100_000_000_000;
  const ts = getTerminalTimestampMs(t);
  if (ts !== null) score += ts;
  return score;
}

function selectPrimary(items: TerminalTelemetry[]): { primary: TerminalTelemetry; duplicates: TerminalTelemetry[] } {
  const sorted = [...items].sort((a, b) => getScoreForPrimary(b) - getScoreForPrimary(a));
  return {
    primary: sorted[0]!,
    duplicates: sorted.slice(1)
  };
}

function isValidLocalIp(ip?: string): boolean {
  if (!ip) return false;
  const trimmed = ip.trim();
  return (
    trimmed.length > 0 &&
    trimmed !== 'No disponible' &&
    !trimmed.startsWith('127.') &&
    !trimmed.startsWith('169.254.')
  );
}

function isMeaningfulName(name?: string): boolean {
  if (!name) return false;
  const trimmed = name.trim();
  return trimmed.length > 1 && trimmed !== '#' && trimmed.toUpperCase() !== 'UNKNOWN-PC';
}

export function findDuplicateGroups(terminals: TerminalTelemetry[]): DuplicateGroup[] {
  const groups: DuplicateGroup[] = [];
  const consumedIds = new Set<string>();

  const getKey = (t: TerminalTelemetry) => t.id || `${t.client_id}_${t.terminal_id}`;

  const addBucketGroups = (
    map: Map<string, TerminalTelemetry[]>,
    reason: string,
    confidence: 'high' | 'medium',
    prefix: string
  ) => {
    for (const [bucketKey, list] of map.entries()) {
      const remaining = list.filter((item) => !consumedIds.has(getKey(item)));
      if (remaining.length < 2) continue;
      const { primary, duplicates } = selectPrimary(remaining);
      for (const item of remaining) {
        consumedIds.add(getKey(item));
      }
      groups.push({
        key: `${prefix}:${bucketKey}`,
        reason,
        confidence,
        primary,
        duplicates
      });
    }
  };

  // 1. Mismo device_id o machine_guid (confianza alta)
  const byDevice = new Map<string, TerminalTelemetry[]>();
  for (const t of terminals) {
    const devKey = (t.device_id || t.machine_guid || '').trim().toUpperCase();
    if (!devKey) continue;
    const arr = byDevice.get(devKey) ?? [];
    arr.push(t);
    byDevice.set(devKey, arr);
  }
  addBucketGroups(byDevice, 'Mismo device_id / machine_guid en múltiples documentos', 'high', 'dev');

  // 2. Mismo client_id + terminal_id (ej. migración doc v1 CLIENT_HOST vs doc v2 device_id)
  const byClientHost = new Map<string, TerminalTelemetry[]>();
  for (const t of terminals) {
    if (consumedIds.has(getKey(t))) continue;
    if (!isMeaningfulName(t.client_id) || !isMeaningfulName(t.terminal_id)) continue;
    const key = `${t.client_id.trim().toUpperCase()}|${t.terminal_id.trim().toUpperCase()}`;
    const arr = byClientHost.get(key) ?? [];
    arr.push(t);
    byClientHost.set(key, arr);
  }
  addBucketGroups(
    byClientHost,
    'Mismo código de cliente y hostname (posible documento heredado v1)',
    'high',
    'host'
  );

  // 3. Mismo client_id + delegación + IP privada real (cambio de hostname / nombre interno)
  const byClientIp = new Map<string, TerminalTelemetry[]>();
  for (const t of terminals) {
    if (consumedIds.has(getKey(t))) continue;
    if (!isMeaningfulName(t.client_id) || !isValidLocalIp(t.system?.ip_private)) continue;
    const del = normalizeDelegation(t.delegation);
    const key = `${t.client_id.trim().toUpperCase()}|${del}|${t.system.ip_private!.trim()}`;
    const arr = byClientIp.get(key) ?? [];
    arr.push(t);
    byClientIp.set(key, arr);
  }
  addBucketGroups(
    byClientIp,
    'Mismo cliente, delegación e IP local con distinto hostname o nombre interno',
    'medium',
    'ip'
  );

  // 4. Mismo client_id + client_name + delegación con distinto terminal_id (cambio de hostname)
  // Solo aplica si algún candidato carece de device_id (v1 heredado) y no tienen IPs privadas distintas conocidas
  const byClientName = new Map<string, TerminalTelemetry[]>();
  for (const t of terminals) {
    if (consumedIds.has(getKey(t))) continue;
    if (!isMeaningfulName(t.client_id) || !isMeaningfulName(t.client_name)) continue;
    const del = normalizeDelegation(t.delegation);
    const key = `${t.client_id.trim().toUpperCase()}|${t.client_name.trim().toUpperCase()}|${del}`;
    const arr = byClientName.get(key) ?? [];
    arr.push(t);
    byClientName.set(key, arr);
  }
  const filteredByClientName = new Map<string, TerminalTelemetry[]>();
  for (const [bucketKey, list] of byClientName.entries()) {
    if (list.length < 2) continue;
    const allHaveDistinctDeviceIds =
      list.every((t) => Boolean(t.device_id)) &&
      new Set(list.map((t) => t.device_id!.trim().toUpperCase())).size === list.length;
    const allHaveDistinctValidIps =
      list.every((t) => isValidLocalIp(t.system?.ip_private)) &&
      new Set(list.map((t) => t.system.ip_private!.trim())).size === list.length;
    if (allHaveDistinctDeviceIds || allHaveDistinctValidIps) {
      continue;
    }
    filteredByClientName.set(bucketKey, list);
  }
  addBucketGroups(
    filteredByClientName,
    'Mismo cliente y nombre interno con distinto hostname',
    'medium',
    'name'
  );

  return groups;
}

export function buildConsolidatedPrimaryPatch(
  primary: TerminalTelemetry,
  duplicate: TerminalTelemetry
): { last_changes?: ChangeLogEntry[]; database?: DatabaseMetrics } {
  const patch: { last_changes?: ChangeLogEntry[]; database?: DatabaseMetrics } = {};

  const primaryChanges = Array.isArray(primary.last_changes) ? primary.last_changes : [];
  const dupChanges = Array.isArray(duplicate.last_changes) ? duplicate.last_changes : [];
  const combined = [...primaryChanges, ...dupChanges]
    .filter((c) => Boolean(c && c.summary))
    .sort((a, b) => (parseTimestampMs(b.timestamp) ?? 0) - (parseTimestampMs(a.timestamp) ?? 0));

  const seen = new Set<string>();
  const deduped: ChangeLogEntry[] = [];
  for (const chg of combined) {
    const sig = `${chg.field || ''}|${chg.summary}|${chg.timestamp || ''}`;
    if (!seen.has(sig)) {
      seen.add(sig);
      deduped.push(chg);
    }
  }
  if (deduped.length > 0) {
    patch.last_changes = deduped.slice(0, 10);
  }

  const primaryHasDb = primary.database && Object.keys(primary.database).length > 0;
  const dupHasDb = duplicate.database && Object.keys(duplicate.database).length > 0;
  if (!primaryHasDb && dupHasDb) {
    patch.database = duplicate.database;
  }

  return patch;
}
