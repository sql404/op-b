'use strict';
'require view';
'require fs';
'require ui';

function runUpdater(args) {
	return fs.exec('/usr/sbin/h5000m-online-upgrade', args).catch(function(err) {
		return { code: -1, stdout: '', stderr: String(err && err.message || err) };
	});
}

function parseJson(text) {
	try {
		return JSON.parse(text || '');
	} catch (e) {
		return null;
	}
}

function formatSize(bytes) {
	var n = Number(bytes) || 0;
	if (n >= 1024 * 1024)
		return (n / 1024 / 1024).toFixed(2) + ' MB';
	if (n >= 1024)
		return (n / 1024).toFixed(1) + ' KB';
	return n + ' B';
}

return view.extend({
	load: function() {
		return runUpdater(['status']).then(function(res) {
			return parseJson(res.stdout) || { stage: 'idle', message: '就绪' };
		});
	},

	render: function(initial) {
		var statusBox = E('pre', { 'style': 'white-space:pre-wrap;word-break:break-word' }, '');
		var infoBox = E('div', { 'style': 'margin:0.75em 0;white-space:pre-wrap;word-break:break-word' }, '尚未检查更新。');
		var tokenInput = E('input', {
			'type': 'password',
			'class': 'cbi-input-password',
			'placeholder': '仓库公开时可留空；私有仓库填写只读 fine-grained PAT',
			'autocomplete': 'off',
			'style': 'width:65%;min-width:260px'
		});
		var upgradeBtn = E('button', { 'class': 'cbi-button cbi-button-action important', 'disabled': true }, '下载并升级');
		var timer = null;
		var reconnectStarted = false;
		var lastStage = '';
		var reconnectDelay = null;

		function triggerReconnect() {
			if (reconnectStarted || lastStage === 'failed' || lastStage === 'up_to_date')
				return;
			reconnectStarted = true;
			if (timer) {
				window.clearInterval(timer);
				timer = null;
			}
			ui.awaitReconnect(window.location.host);
		}

		function setStatus(st) {
			if (!st)
				return;
			lastStage = st.stage || 'idle';
			statusBox.textContent = '阶段：' + (st.stage || 'idle') + '\n' +
				(st.message || '') +
				(st.tag ? '\n目标版本：' + st.tag : '') +
				(st.current ? '\n当前版本：' + st.current : '');
			if (st.stage === 'failed') {
				upgradeBtn.disabled = false;
				if (timer) {
					window.clearInterval(timer);
					timer = null;
				}
			}
			if (st.stage === 'rebooting' && reconnectDelay === null) {
				reconnectDelay = window.setTimeout(triggerReconnect, 8000);
			}
			if (st.stage === 'flashing' && reconnectDelay === null) {
				// sysupgrade may reboot before returning to our wrapper; if status
				// polling stops responding, refreshStatus() triggers reconnect.
				reconnectDelay = window.setTimeout(triggerReconnect, 45000);
			}
		}

		function refreshStatus() {
			return runUpdater(['status']).then(function(res) {
				var st = parseJson(res.stdout);
				if (st) {
					setStatus(st);
					return st;
				}
				if (lastStage === 'flashing' || lastStage === 'rebooting')
					triggerReconnect();
				return null;
			});
		}

		function startPolling() {
			if (timer)
				return;
			timer = window.setInterval(refreshStatus, 2000);
		}

		var checkBtn = E('button', { 'class': 'cbi-button cbi-button-action', 'click': function() {
			checkBtn.disabled = true;
			infoBox.textContent = '正在检查最新 Release...';
			runUpdater(['check']).then(function(res) {
				var data = parseJson(res.stdout);
				if (!data || !data.ok) {
					infoBox.textContent = '检查失败：' + ((data && data.message) || res.stderr || '未知错误');
					return;
				}
				var lines = [
					'当前版本：' + (data.current || '未知'),
					'最新 Release：' + data.tag,
					'发布时间：' + (data.published_at || '未知'),
					'固件：' + data.asset + '（' + formatSize(data.size) + '）',
					data.update_available ? '发现新版本，可以点击“下载并升级”。' : '当前已是最新 Release。'
				];
				if (!data.token_configured)
					lines.push('提示：尚未保存 GitHub Token；若仓库仍为私有，下载会失败。');
				infoBox.textContent = lines.join('\n');
				upgradeBtn.disabled = !data.update_available;
			}).then(function() {
				checkBtn.disabled = false;
			});
		} }, '检查最新版本');

		var saveTokenBtn = E('button', { 'class': 'cbi-button cbi-button-apply', 'click': function() {
			var token = tokenInput.value.trim();
			if (!token) {
				infoBox.textContent = '请输入 Token，或使用“清除 Token”。';
				return;
			}
			saveTokenBtn.disabled = true;
			runUpdater(['set-token', token]).then(function(res) {
				var data = parseJson(res.stdout);
				tokenInput.value = '';
				infoBox.textContent = (data && data.message) || res.stderr || 'Token 保存失败';
			}).then(function() {
				saveTokenBtn.disabled = false;
			});
		} }, '保存 Token');

		var clearTokenBtn = E('button', { 'class': 'cbi-button cbi-button-reset', 'click': function() {
			runUpdater(['clear-token']).then(function(res) {
				var data = parseJson(res.stdout);
				infoBox.textContent = (data && data.message) || res.stderr || 'Token 清除失败';
			});
		} }, '清除 Token');

		upgradeBtn.addEventListener('click', function() {
			if (!window.confirm('确定要下载并升级到最新 Release 吗？升级过程中请勿断电或关闭电源。'))
				return;
			upgradeBtn.disabled = true;
			reconnectStarted = false;
			lastStage = '';
			if (reconnectDelay !== null) {
				window.clearTimeout(reconnectDelay);
				reconnectDelay = null;
			}
			runUpdater(['start']).then(function(res) {
				var st = parseJson(res.stdout);
				if (st) {
					setStatus(st);
					if (st.stage !== 'failed')
						startPolling();
				} else {
					setStatus({ stage: 'failed', message: res.stderr || '无法启动在线升级' });
				}
			});
		});

		setStatus(initial);

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, 'H5000M 在线升级'),
			E('div', { 'class': 'cbi-map-descr' },
				'从 GitHub Releases 下载本固件最新的 squashfs-sysupgrade 镜像，校验 SHA256 和镜像格式后调用 sysupgrade 保留配置升级。升级期间请勿断电。'),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, 'GitHub 访问 Token'),
				E('p', {}, '仓库为私有时，需要保存仅具备 Contents: Read 权限的 GitHub fine-grained PAT；保存后文件权限为 0600（仅 root 可读）。仓库改为公开后可以清除 Token。'),
				E('div', {}, [ tokenInput, ' ', saveTokenBtn, ' ', clearTokenBtn ])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, '检查与升级'),
				E('div', {}, [ checkBtn, ' ', upgradeBtn ]),
				infoBox
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, '升级状态'),
				statusBox
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('p', {}, '提示：升级失败时固件不会被替换；可查看 /tmp/h5000m-upgrade/validate.log、/tmp/h5000m-upgrade/install.log 和 /tmp/h5000m-upgrade/curl.err。若标准 LuCI 上传页面无响应，请先确认使用 HTTPS、固件文件为 squashfs-sysupgrade.bin，并查看系统日志。')
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
