import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import './styles/components.css';
import './styles/calm.css';
import { ToastProvider } from './components';
import { I18nProvider } from './i18n';
import { App } from './App';

// Electron renders at zoom 1; a browser tab (often zoomed / DPI-scaled)
// looks bigger. Scale the browser preview down to Electron's sizes.
if (!window.garage) document.documentElement.classList.add('gm-browser');

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <I18nProvider>
      <ToastProvider><App /></ToastProvider>
    </I18nProvider>
  </StrictMode>,
);
