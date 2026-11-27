// URL du backend.
// - "same-origin" (ou vide) : l'API et les fichiers sont servis par le même hôte que
//   l'application (reverse proxy nginx/Apache sur /api et /uploads). C'est le mode utilisé
//   par l'image Docker de production : aucune URL absolue n'est figée au build.
// - une URL absolue (http://localhost:8083) : développement, ou backend sur un autre hôte.
const configuredUrl = ((import.meta.env.VITE_BACKEND_URL as string | undefined) ?? '').trim();
const useSameOrigin = configuredUrl === '' || configuredUrl === 'same-origin' || configuredUrl === '/';

export const BACKEND_BASE_URL = useSameOrigin
  ? (import.meta.env.DEV ? 'http://localhost:8083' : '')
  : configuredUrl.replace(/\/+$/, '');
export const API_BASE_URL = `${BACKEND_BASE_URL}/api`;