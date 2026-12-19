const paths = {
  home: 'M3 11a3 3 0 0 1 1.1-2.3l6-4.9a3 3 0 0 1 3.8 0l6 4.9A3 3 0 0 1 21 11v7a3 3 0 0 1-3 3h-3v-6a1 1 0 0 0-1-1h-4a1 1 0 0 0-1 1v6H6a3 3 0 0 1-3-3Z',
  network: 'M12 3v3m0 12v3M3 12h3m12 0h3M5.6 5.6l2.1 2.1m8.6 8.6 2.1 2.1m0-12.8-2.1 2.1m-8.6 8.6-2.1 2.1M16 12a4 4 0 1 1-8 0 4 4 0 0 1 8 0Z',
  doctor: 'M12 3 4 6v6c0 4.5 3.2 7.4 8 9 4.8-1.6 8-4.5 8-9V6l-8-3ZM8 12h2l1.5-3 2 6 1.5-3h2',
  shield: 'M12 3 4 6v6c0 4.5 3.2 7.4 8 9 4.8-1.6 8-4.5 8-9V6l-8-3ZM9 12l2 2 4-5',
  logs: 'M5 3h11l3 3v15H5V3ZM9 11h6M9 15h6M9 7h3M16 3v4h3',
  refresh: 'M20 6v5h-5M4 18v-5h5M6.1 9a7 7 0 0 1 11.5-2.6L20 11M4 13l2.4 4.6A7 7 0 0 0 18 15',
  sun: 'M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5M17 12a5 5 0 1 1-10 0 5 5 0 0 1 10 0Z',
  moon: 'M21 14A9 9 0 0 1 10 3a9 9 0 1 0 11 11Z',
  play: 'M8 5v14l11-7L8 5Z',
  check: 'M4 12l5 5L20 6',
  warning: 'M12 3 2 21h20L12 3ZM12 9v5m0 3v.1',
  error: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18ZM9 9l6 6m0-6-6 6',
  info: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18ZM12 11v6m0-10v.1',
  github: 'M9 19c-4 1.5-4-2.5-6-3m12 5v-3.9c0-1 .1-1.4-.5-2 2.8-.3 5.5-1.4 5.5-6A4.6 4.6 0 0 0 18.8 6 4.2 4.2 0 0 0 18.7 3S17.5 2.6 15 4.4a13.4 13.4 0 0 0-7 0C5.5 2.6 4.3 3 4.3 3a4.2 4.2 0 0 0-.1 3A4.6 4.6 0 0 0 3 9.1c0 4.6 2.7 5.7 5.5 6-.6.6-.6 1-.5 2V21',
  plus: 'M12 5v14M5 12h14',
  trash: 'M4 7h16M9 7V4h6v3M6 7l1 14h10l1-14M10 11v6m4-6v6',
  search: 'M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0Zm-2 5 6 6',
  folder: 'M3 7h6l2 2h10v11H3V7Zm0 5h18',
  settings: 'M4 7h5m4 0h7M4 17h9m4 0h3M9 4v6m4 4v6',
  close: 'M6 6l12 12M6 18 18 6',
  external: 'M14 4h6v6m0-6-9 9M18 13v7H4V6h7',
  download: 'M12 3v12m-5-5 5 5 5-5M5 20h14',
} as const;
export type IconName = keyof typeof paths;
export function Icon({ name, size = 16 }: { name: IconName; size?: number }) {
  return <svg className="ui-icon" width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d={paths[name]} /></svg>;
}
export function BrandMark({ size = 28 }: { size?: number }) {
  return <svg width={size} height={size} viewBox="0 0 32 32" fill="none" aria-hidden="true"><path d="M16 3 5 7.5V15c0 6.2 4.3 10.5 11 13 6.7-2.5 11-6.8 11-13V7.5L16 3Z" stroke="currentColor" strokeWidth="1.7"/><path d="M16 8v15M11.5 12.5 16 10l4.5 2.5M11 17l5 3 5-3" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round"/></svg>;
}
