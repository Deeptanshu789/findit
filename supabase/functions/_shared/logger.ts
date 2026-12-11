export interface LogFields {
  event: string;
  itemId?: string;
  matchId?: string;
  notificationId?: string;
  userId?: string;
  status?: string;
  errorCode?: string;
  durationMs?: number;
  detail?: string;
  [key: string]: unknown;
}

export function logInfo(fields: LogFields): void {
  console.log(
    JSON.stringify({
      level: "info",
      ts: new Date().toISOString(),
      ...fields,
    }),
  );
}

export function logError(fields: LogFields): void {
  console.error(
    JSON.stringify({
      level: "error",
      ts: new Date().toISOString(),
      ...fields,
    }),
  );
}
