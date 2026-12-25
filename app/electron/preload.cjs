const { contextBridge, ipcRenderer } = require('electron');
contextBridge.exposeInMainWorld('garage', {
  view: (name) => ipcRenderer.invoke('garage:view', name),
  call: (fn, args) => ipcRenderer.invoke('garage:call', fn, args),
  backup: () => ipcRenderer.invoke('garage:backup'),
  status: () => ipcRenderer.invoke('garage:status'),
  printPdf: (title) => ipcRenderer.invoke('garage:printPdf', title),
  savePhoto: (name, data) => ipcRenderer.invoke('garage:savePhoto', name, data),
  readPhoto: (path) => ipcRenderer.invoke('garage:readPhoto', path),
});
