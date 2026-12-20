const STORAGE_KEY = 'photoUploaderSettings';
const DEFAULT_SETTINGS = {
  serverURL: '',
  token: '',
  compressImages: false
};

function normalizeServerURL(raw) {
  return String(raw || '').trim().replace(/\/+$/, '');
}

function isValidServerURL(url) {
  return /^https?:\/\/[^\s/]+/i.test(url);
}

function getSettings() {
  try {
    const saved = wx.getStorageSync(STORAGE_KEY);
    if (saved && typeof saved === 'object') {
      return Object.assign({}, DEFAULT_SETTINGS, saved);
    }
  } catch (e) {
    // 读取失败时使用默认设置
  }
  return Object.assign({}, DEFAULT_SETTINGS);
}

function saveSettings(settings) {
  const merged = Object.assign({}, DEFAULT_SETTINGS, settings);
  merged.serverURL = normalizeServerURL(merged.serverURL);
  merged.token = String(merged.token || '').trim();
  merged.compressImages = !!merged.compressImages;
  wx.setStorageSync(STORAGE_KEY, merged);
  return merged;
}

module.exports = {
  getSettings,
  saveSettings,
  normalizeServerURL,
  isValidServerURL
};
