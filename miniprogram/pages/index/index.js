const {
  getSettings,
  normalizeServerURL,
  isValidServerURL
} = require('../../utils/settings');

function pad(value, length) {
  let text = String(value);
  while (text.length < length) {
    text = '0' + text;
  }
  return text;
}

function formatSize(bytes) {
  const size = Number(bytes) || 0;
  if (size >= 1024 * 1024 * 1024) {
    return (size / (1024 * 1024 * 1024)).toFixed(2) + ' GB';
  }
  if (size >= 1024 * 1024) {
    return (size / (1024 * 1024)).toFixed(1) + ' MB';
  }
  if (size >= 1024) {
    return Math.round(size / 1024) + ' KB';
  }
  return size + ' B';
}

function extensionOf(tempFilePath, fileType) {
  const match = /\.([A-Za-z0-9]+)$/.exec(String(tempFilePath || ''));
  const ext = match ? match[1].toLowerCase() : '';
  const imageExts = ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'heif', 'avif'];
  const videoExts = ['mp4', 'mov', 'm4v', 'webm'];
  if (fileType === 'video') {
    return videoExts.indexOf(ext) >= 0 ? ext : 'mp4';
  }
  return imageExts.indexOf(ext) >= 0 ? ext : 'jpg';
}

function randomHex(length) {
  let text = '';
  while (text.length < length) {
    text += Math.floor(Math.random() * 16).toString(16);
  }
  return text;
}

Page({
  data: {
    serverURL: '',
    hasServer: false,
    connected: false,
    checking: false,
    items: [],
    uploading: false,
    currentId: '',
    counts: {
      total: 0,
      pending: 0,
      uploading: 0,
      done: 0,
      failed: 0
    }
  },

  onLoad() {
    this.settings = getSettings();
  },

  onShow() {
    this.settings = getSettings();
    const base = normalizeServerURL(this.settings.serverURL);
    const hasServer = isValidServerURL(base);
    this.setData({
      serverURL: base,
      hasServer
    });
    if (hasServer) {
      this.checkHealth();
    } else {
      this.setData({ connected: false });
    }
  },

  goSettings() {
    wx.navigateTo({ url: '/pages/settings/settings' });
  },

  refreshHealth() {
    if (!this.data.hasServer) {
      this.goSettings();
      return;
    }
    this.checkHealth();
  },

  checkHealth() {
    const base = normalizeServerURL(this.data.serverURL);
    if (!isValidServerURL(base)) {
      this.setData({ connected: false });
      return;
    }
    this.setData({ checking: true });
    wx.request({
      url: base + '/api/health',
      method: 'GET',
      timeout: 8000,
      success: (res) => {
        const ok = res.statusCode === 200 && res.data && res.data.ok === true;
        this.setData({ checking: false, connected: ok });
      },
      fail: () => {
        this.setData({ checking: false, connected: false });
      }
    });
  },

  chooseMedia() {
    const compress = !!(this.settings && this.settings.compressImages);
    wx.chooseMedia({
      count: 20,
      mediaType: ['image', 'video'],
      sourceType: ['album'],
      sizeType: compress ? ['compressed'] : ['original'],
      maxDuration: 60,
      success: (res) => {
        const now = new Date();
        const stamp = '' + now.getFullYear() + pad(now.getMonth() + 1, 2) + pad(now.getDate(), 2) +
          '_' + pad(now.getHours(), 2) + pad(now.getMinutes(), 2) + pad(now.getSeconds(), 2);
        const added = (res.tempFiles || []).map((file) => {
          const fileType = file.fileType === 'video' ? 'video' : 'image';
          const ext = extensionOf(file.tempFilePath, fileType);
          const prefix = fileType === 'video' ? 'VID' : 'IMG';
          const name = prefix + '_' + stamp + '_' + randomHex(4) + '.' + ext;
          return {
            id: 'u' + Date.now() + '_' + randomHex(6),
            tempFilePath: file.tempFilePath,
            thumbPath: fileType === 'video' ? (file.thumbTempFilePath || '') : file.tempFilePath,
            fileType,
            size: file.size || 0,
            sizeText: formatSize(file.size),
            name,
            status: 'pending',
            progress: 0,
            serverFileName: '',
            error: ''
          };
        });
        if (!added.length) {
          return;
        }
        this.setData({ items: this.data.items.concat(added) });
        this.recomputeCounts();
      },
      fail: (err) => {
        const msg = (err && err.errMsg) || '';
        if (msg.indexOf('cancel') >= 0) {
          return;
        }
        wx.showToast({ title: '选择失败', icon: 'none' });
      }
    });
  },

  recomputeCounts() {
    const counts = { total: 0, pending: 0, uploading: 0, done: 0, failed: 0 };
    this.data.items.forEach((item) => {
      counts.total += 1;
      if (counts[item.status] !== undefined) {
        counts[item.status] += 1;
      }
    });
    this.setData({ counts });
  },

  updateItem(id, patch) {
    const index = this.data.items.findIndex((item) => item.id === id);
    if (index < 0) {
      return;
    }
    const data = {};
    Object.keys(patch).forEach((key) => {
      data['items[' + index + '].' + key] = patch[key];
    });
    this.setData(data);
    this.recomputeCounts();
  },

  removeItem(event) {
    const id = event.currentTarget.dataset.id;
    const items = this.data.items.filter((item) => item.id !== id);
    this.setData({ items });
    this.recomputeCounts();
  },

  clearDone() {
    const items = this.data.items.filter((item) => item.status !== 'done');
    this.setData({ items });
    this.recomputeCounts();
  },

  retryItem(event) {
    const id = event.currentTarget.dataset.id;
    this.updateItem(id, { status: 'pending', error: '', progress: 0 });
    this.ensureUploading();
  },

  ensureUploading() {
    if (this.data.uploading) {
      return;
    }
    this.setData({ uploading: true });
    this.uploadNext();
  },

  startUpload() {
    if (this.data.uploading) {
      return;
    }
    if (!this.data.hasServer) {
      wx.showModal({
        title: '还没有设置服务器',
        content: '请先填写电脑上的服务端地址，例如 http://192.168.1.100:8000',
        confirmText: '去设置',
        success: (res) => {
          if (res.confirm) {
            this.goSettings();
          }
        }
      });
      return;
    }
    // 重新开始上传时，把之前失败的项也重新排队
    let changed = false;
    const items = this.data.items.map((item) => {
      if (item.status === 'failed') {
        changed = true;
        return Object.assign({}, item, { status: 'pending', error: '', progress: 0 });
      }
      return item;
    });
    if (changed) {
      this.setData({ items });
    }
    this.recomputeCounts();
    if (!this.data.counts.pending) {
      wx.showToast({ title: '没有待上传的文件', icon: 'none' });
      return;
    }
    this.ensureUploading();
  },

  uploadNext() {
    const next = this.data.items.find((item) => item.status === 'pending');
    if (!next) {
      const failed = this.data.counts.failed;
      this.setData({ uploading: false, currentId: '' });
      wx.showToast({
        title: failed > 0 ? ('上传结束，' + failed + ' 项失败') : '全部上传完成',
        icon: 'none'
      });
      if (this.data.hasServer) {
        this.checkHealth();
      }
      return;
    }
    this.startOne(next);
  },

  startOne(item) {
    const base = normalizeServerURL(this.data.serverURL);
    const settings = this.settings || getSettings();
    const url = base + '/api/shortcut-upload?name=' + encodeURIComponent(item.name);
    const header = {};
    if (settings.token) {
      header['X-Upload-Token'] = settings.token;
    }
    this.updateItem(item.id, { status: 'uploading', progress: 0, error: '', serverFileName: '' });
    this.setData({ currentId: item.id });
    let finished = false;
    const task = wx.uploadFile({
      url,
      filePath: item.tempFilePath,
      name: 'file',
      header,
      timeout: 1800000,
      success: (res) => {
        let data = null;
        try {
          data = typeof res.data === 'string' ? JSON.parse(res.data) : res.data;
        } catch (e) {
          data = null;
        }
        if (res.statusCode === 200 && data && data.ok) {
          this.updateItem(item.id, {
            status: 'done',
            progress: 100,
            serverFileName: data.fileName || item.name
          });
        } else {
          const message = (data && data.error) || ('服务器返回 HTTP ' + res.statusCode);
          this.updateItem(item.id, { status: 'failed', error: message });
        }
      },
      fail: (err) => {
        const message = (err && err.errMsg) || '网络错误';
        this.updateItem(item.id, { status: 'failed', error: message });
      },
      complete: () => {
        if (finished) {
          return;
        }
        finished = true;
        this.setData({ currentId: '' });
        this.uploadNext();
      }
    });
    if (typeof task.onProgressUpdate === 'function') {
      task.onProgressUpdate((res) => {
        const progress = Math.max(0, Math.min(100, Math.round(res.progress || 0)));
        this.updateItem(item.id, { progress });
      });
    }
  }
});
