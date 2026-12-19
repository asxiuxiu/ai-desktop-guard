import type { GuardBridge } from '../shared/types';

declare global {
  interface Window { aiguard: GuardBridge }
}
export {};
