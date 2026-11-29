const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('metastreamKiosk', {
  powerOff: () => ipcRenderer.send('kiosk:power-off'),
});
