const {
  getSettings,
  saveSettings,
  normalizeServerURL,
  isValidServerURL
} = require('../../utils/settings');

const URL_ERROR = '请填写以 http:// 或 https:// 开头的服务器地址，例如 http://192.168.1.100:8000';

Page({
  data: {
    serverURL: '',
    token: '',
    compressImages: false,
    testing: false,
    testResult: '',
    testOk: false
  },

  onShow() {
    const settings = getSettings();
    this.setData({
      serverURL: settings.serverURL,
      token: settings.token,
      compressImages: settings.compressImages
    });
  },

  onServerURLInput(event) {
    this.setData({ serverURL: event.detail.value, testResult: '' });
  },

  onTokenInput(event) {
    this.setData({ token: event.detail.value, testResult: '' });
  },

  onCompressChange(event) {
    this.setData({ compressImages: !!event.detail.value });
  },

  testConnection() {
    const base = normalizeServerURL(this.data.serverURL);
    if (!isValidServerURL(base)) {
      this.setData({ testResult: URL_ERROR, testOk: false });
      return;
    }
    this.setData({ testing: true, testResult: '' });
    wx.request({
      url: base + '/api/health',
      method: 'GET',
      timeout: 10000,
      success: (res) => {
        if (res.statusCode === 200 && res.data && res.data.ok === true) {
          this.setData({ testing: false, testOk: true, testResult: '连接成功，可以开始上传' });
        } else {
          this.setData({
            testing: false,
            testOk: false,
            testResult: '服务器响应异常（HTTP ' + res.statusCode + '）'
          });
        }
      },
      fail: (err) => {
        const detail = (err && err.errMsg) || '网络错误';
        this.setData({
          testing: false,
          testOk: false,
          testResult: '连接失败：' + detail + '。请确认手机和电脑在同一 Wi-Fi、服务端窗口开着，' +
            '并在开发版/体验版右上角菜单打开「调试」（或勾选「不校验合法域名」）。'
        });
      }
    });
  },

  save() {
    const base = normalizeServerURL(this.data.serverURL);
    if (!isValidServerURL(base)) {
      wx.showToast({ title: '服务器地址无效', icon: 'none' });
      return;
    }
    saveSettings({
      serverURL: base,
      token: this.data.token,
      compressImages: this.data.compressImages
    });
    wx.showToast({ title: '已保存', icon: 'success' });
    setTimeout(() => {
      wx.navigateBack({
        delta: 1,
        fail: () => {
          wx.reLaunch({ url: '/pages/index/index' });
        }
      });
    }, 400);
  }
});
