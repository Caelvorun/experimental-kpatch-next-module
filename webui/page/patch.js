import { exec, spawn, toast } from 'kernelsu-alt';
import { modDir, escapeShell } from '../index.js';
import { handleFileUpload, uploadFile, openBatchReportDialog, escapeHtml, getAbiBadge } from './kpm.js';
import { getString } from '../language.js';
import {
    EXTRA_ITEM_MAX_NUM,
    validateKpmMetadata,
    processKpmBatch,
    buildEmbedPatchArgs,
} from './kpm-batch.js';

function uInt2String(ver) {
    const val = typeof ver === 'string' ? parseInt(ver, 16) : ver;

    const major = (val & 0xff0000) >> 16;
    const minor = (val & 0x00ff00) >> 8;
    const patch = (val & 0x0000ff);

    return `${major}.${minor}.${patch}`;
}

function getMajorMinor(ver) {
    if (!ver) return '';
    const parts = String(ver).split('.');
    return parts.length >= 2 ? `${parts[0]}.${parts[1]}` : '';
}

function classifyBackendDiff(currentVer, stagedVer) {
    if (!stagedVer) return 'unknown';
    if (!currentVer) return 'fresh';
    const curMM = getMajorMinor(currentVer);
    const newMM = getMajorMinor(stagedVer);
    if (curMM && newMM && curMM !== newMM) return 'abi_incompatible';
    if (currentVer !== stagedVer) return 'backend_upgrade';
    return 'same';
}

function parseIni(str) {
    const result = {};
    let currentSection = null;
    str.split('\n').forEach(line => {
        line = line.trim();
        if (!line || line.startsWith(';')) return;
        if (line.startsWith('[') && line.endsWith(']')) {
            currentSection = line.slice(1, -1);
            result[currentSection] = {};
        } else if (line.includes('=')) {
            const parts = line.split('=');
            const key = parts[0].trim();
            const value = parts.slice(1).join('=').trim();
            if (currentSection) {
                result[currentSection][key] = value;
            } else {
                result[key] = value;
            }
        }
    });
    return result;
}

async function getInstalledVersion() {
    if (import.meta.env.DEV) return uInt2String('c06');
    const working = await exec(`kpatch hello`, { env: { PATH: `${modDir}/bin` } });
    if (working.stdout.trim() === '') return null;
    const version = await exec(`kpatch kpver`, { env: { PATH: `${modDir}/bin` } });
    return uInt2String(version.stdout.trim());
}

let bootSlot = '';
let bootDev = '';
let kimgInfo = { banner: '', patched: false, kpver: '' };
let kpimgInfo = { version: '', compile_time: '', config: '' };
let existedExtras = [];
let newExtras = [];

async function getStagedKpimgVersion() {
    if (kpimgInfo.version) return uInt2String(kpimgInfo.version);
    if (import.meta.env.DEV) return uInt2String('0x0d10');
    const result = await exec(`kptools -l -k ${modDir}/bin/kpimg`, { env: { PATH: `${modDir}/bin` } });
    const ini = parseIni(result.stdout || '');
    if (ini.kpimg && ini.kpimg.version) {
        kpimgInfo.version = ini.kpimg.version;
        kpimgInfo.compile_time = ini.kpimg.compile_time || '';
        kpimgInfo.config = ini.kpimg.config || '';
        return uInt2String(ini.kpimg.version);
    }
    return '';
}

async function getKpimgInfo() {
    if (kpimgInfo.version) {
        document.getElementById('kpimg-version').textContent = getString('info_version', uInt2String(kpimgInfo.version));
        document.getElementById('kpimg-time').textContent = getString('info_time', kpimgInfo.compile_time);
        document.getElementById('kpimg-config').textContent = getString('info_config', kpimgInfo.config);
        document.getElementById('kpimg').classList.remove('animate-hidden');
        return;
    }
    const result = await exec(`kptools -l -k ${modDir}/bin/kpimg`, { env: { PATH: `${modDir}/bin` } });
    if (import.meta.env.DEV) {
        result.stdout = `[kpimg]\nversion=0xc06\ncompile_time=11:08:10 Dec 30 2025\nconfig=linux,release`;
    }
    const ini = parseIni(result.stdout);
    if (ini.kpimg) {
        kpimgInfo.version = ini.kpimg.version;
        kpimgInfo.compile_time = ini.kpimg.compile_time;
        kpimgInfo.config = ini.kpimg.config;

        document.getElementById('kpimg-version').textContent = getString('info_version', uInt2String(ini.kpimg.version));
        document.getElementById('kpimg-time').textContent = getString('info_time', ini.kpimg.compile_time);
        document.getElementById('kpimg-config').textContent = getString('info_config', ini.kpimg.config);
    }
    document.getElementById('kpimg').classList.remove('animate-hidden');
}

function extractBootimg(bootDev) {
    const child = spawn('magiskboot', ['unpack', bootDev], {
        cwd: `${modDir}/tmp`,
        env: { PATH: `${modDir}/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH` }
    });
    child.on('exit', () => {
        parseBootimg();
    });
}

async function parseBootimg() {
    if (import.meta.env.DEV) {
        document.getElementById('kernel-info').textContent = `6.18-Linux`;
        document.getElementById('kernel').classList.remove('animate-hidden');
        return;
    }

    let stdout = '', stderr = '';
    const result = spawn('kptools', ['-l', '-i', 'kernel'], {
        cwd: `${modDir}/tmp`,
        env: { PATH: `${modDir}/bin:${modDir}/tmp:$PATH` }
    });

    result.stdout.on('data', (data) => stdout += data + '\n');
    result.stderr.on('data', (data) => stderr += data);

    const errno = await new Promise((resolve) => {
        result.on('exit', (code) => resolve(code));
    });

    if (errno !== 0) {
        toast(getString('msg_failed_parse_kernel', stderr));
        return;
    }

    const ini = parseIni(stdout);

    if (ini.kernel) {
        kimgInfo.banner = ini.kernel.banner;
        kimgInfo.patched = ini.kernel.patched === 'true';
        kimgInfo.kpver = (kimgInfo.patched && ini.kpimg && ini.kpimg.version) ? uInt2String(ini.kpimg.version) : '';

        // Kernel info card
        document.getElementById('kernel-info').textContent = kimgInfo.banner;
        const kernelKpverEl = document.getElementById('kernel-kpver');
        const kernelNoteEl = document.getElementById('kernel-upgrade-note');
        const stagedVer = kpimgInfo.version ? uInt2String(kpimgInfo.version) : '';
        if (kernelKpverEl) {
            kernelKpverEl.textContent = kimgInfo.patched
                ? getString('info_kernel_backend', kimgInfo.kpver || getString('msg_unknown'))
                : getString('info_kernel_unpatched');
        }
        if (kernelNoteEl) {
            const diff = classifyBackendDiff(kimgInfo.kpver, stagedVer);
            if (diff === 'abi_incompatible') {
                kernelNoteEl.textContent = getString('msg_kernel_abi_incompatible', kimgInfo.kpver, stagedVer);
            } else if (diff === 'backend_upgrade') {
                kernelNoteEl.textContent = getString('msg_kernel_new_backend', kimgInfo.kpver, stagedVer);
            } else {
                kernelNoteEl.textContent = '';
            }
        }
        document.getElementById('kernel').classList.remove('animate-hidden');

        if (kimgInfo.patched && ini.kpimg) {
            // Parse extras
            existedExtras = [];
            let kpmNum = parseInt(ini.kernel.extra_num);
            if (isNaN(kpmNum) && ini.extras) {
                kpmNum = parseInt(ini.extras.num);
            }

            if (kpmNum > 0) {
                for (let i = 0; i < kpmNum; i++) {
                    const extra = ini[`extra ${i}`];
                    if (extra && extra.type.toUpperCase() === 'KPM') {
                        existedExtras.push({
                            type: 'KPM',
                            name: extra.name,
                            event: extra.event || 'pre-kernel-init',
                            args: extra.args || '',
                            version: extra.version,
                            license: extra.license,
                            author: extra.author,
                            description: extra.description,
                            abi: extra.abi || '',
                            isNew: false
                        });
                    }
                }
            }
        }
        renderKpmList();
    }
}

async function extractAndParseBootimg() {
    if (bootDev) {
        document.getElementById('bootimg').classList.remove('animate-hidden');
        extractBootimg(bootDev);
        return;
    }

    // Prepare work directory
    const prepare = spawn(`mkdir -p ${modDir}/tmp && rm -rf ${modDir}/tmp/* && cp ${modDir}/bin/kpimg ${modDir}/tmp/`);
    await new Promise((resolve) => {
        prepare.on('exit', () => resolve());
    });

    // get slot and device
    const result = spawn('busybox', ['sh', `${modDir}/patch/boot_extract.sh`], {
        env: { PATH: `${modDir}/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH`, ASH_STANDALONE: '1' }
    });

    result.stdout.on('data', (data) => {
        if (data.match(/SLOT=(.*)/)) {
            bootSlot = data.match(/SLOT=(.*)/)[1].trim();
        } else if (data.match(/BOOTIMAGE=(.*)/)) {
            bootDev = data.match(/BOOTIMAGE=(.*)/)[1].trim();
        }
    });

    let stderr = '';
    result.stderr.on('data', (data) => stderr += data);

    const errno = await new Promise((resolve) => {
        result.on('exit', (code) => resolve(code));
    });

    if (errno !== 0 && !import.meta.env.DEV) {
        toast(getString('msg_boot_extract_failed'), stderr);
        document.getElementById('bootimg-device').textContent = getString('msg_failed_locate_boot');
        return;
    }

    // Bootimg info card
    document.getElementById('bootimg-slot').textContent = bootSlot ? getString('info_slot', bootSlot) : '';
    document.getElementById('bootimg-device').textContent = bootDev ? getString('info_device', bootDev) : getString('info_device_unknown');
    document.getElementById('bootimg').classList.remove('animate-hidden');

    if (bootDev || import.meta.env.DEV) {
        extractBootimg(bootDev);
    }
}

function renderKpmList() {
    const list = document.getElementById('kpm-embed-list');
    list.innerHTML = '';

    const createCard = (item, index, isNew) => {
        const card = document.createElement('div');
        card.className = 'card module-card';
        const abiBadge = getAbiBadge(item);
        card.innerHTML = `
            <div class="module-card-header">
                <div class="flex-header">
                    <div class="module-card-title-row">
                        <div class="module-card-title">${escapeHtml(item.name)}</div>
                        ${abiBadge}
                    </div>
                    ${isNew ? '' : '<div class="tag">' + escapeHtml(getString('info_embedded')) + '</div>'}
                </div>
                <div class="module-card-subtitle">${escapeHtml(item.version || getString('msg_unknown'))}, ${escapeHtml(getString('info_author', item.author || getString('msg_unknown')))}</div>
                <div class="module-card-subtitle">${escapeHtml(getString('info_args', item.args ? item.args : '(null)'))}</div>
            </div>
            <div class="module-card-content">
                <div class="module-card-text">${escapeHtml(item.description || getString('info_no_description'))}</div>
            </div>
            <md-divider></md-divider>
            <div class="module-card-actions">
                <md-filled-tonal-icon-button class="control">
                    <md-icon><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 -960 960 960"><path d="m370-80-16-128q-13-5-24.5-12T307-235l-119 50L78-375l103-78q-1-7-1-13.5v-27q0-6.5 1-13.5L78-585l110-190 119 50q11-8 23-15t24-12l16-128h220l16 128q13 5 24.5 12t22.5 15l119-50 110 190-103 78q1 7 1 13.5v27q0 6.5-2 13.5l103 78-110 190-118-50q-11 8-23 15t-24 12L590-80H370Zm70-80h79l14-106q31-8 57.5-23.5T639-327l99 41 39-68-86-65q5-14 7-29.5t2-31.5q0-16-2-31.5t-7-29.5l86-65-39-68-99 42q-22-23-48.5-38.5T533-694l-13-106h-79l-14 106q-31 8-57.5 23.5T321-633l-99-41-39 68 86 64q-5 15-7 30t-2 32q0 16 2 31t7 30l-86 65 39 68 99-42q22 23 48.5 38.5T427-266l13 106Zm42-180q58 0 99-41t41-99q0-58-41-99t-99-41q-59 0-99.5 41T342-480q0 58 40.5 99t99.5 41Zm-2-140Z" /></svg></md-icon>
                </md-filled-tonal-icon-button>
                <md-filled-tonal-icon-button class="unload">
                    <md-icon><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 -960 960 960"><path d="M280-120q-33 0-56.5-23.5T200-200v-520h-40v-80h200v-40h240v40h200v80h-40v520q0 33-23.5 56.5T680-120H280Zm400-600H280v520h400v-520ZM360-280h80v-360h-80v360Zm160 0h80v-360h-80v360ZM280-720v520-520Z"/></svg></md-icon>
                </md-filled-tonal-icon-button>
            </div>
        `;

        card.querySelector('.control').onclick = () => openOptionDialog(item);
        card.querySelector('.unload').onclick = () => {
            if (isNew) {
                const [removed] = newExtras.splice(index, 1);
                if (removed && removed.fileName) {
                    exec(`rm -f ${escapeShell(`${modDir}/tmp/${removed.fileName}`)}`);
                }
            } else {
                existedExtras.splice(index, 1);
            }
            renderKpmList();
        };

        return card;
    };

    const appendCard = (item, idx, isNew) => {
        const card = createCard(item, idx, isNew);
        list.appendChild(card);
    }

    existedExtras.forEach((item, idx) => appendCard(item, idx, false));
    newExtras.forEach((item, idx) => appendCard(item, idx, true));
}

function openOptionDialog(item) {
    const dialog = document.getElementById('kpm-option-dialog');
    const eventSelect = document.getElementById('kpm-event-select');
    const argsInput = document.getElementById('kpm-args-input');

    eventSelect.value = item.event || 'pre-kernel-init';
    argsInput.value = item.args || '';

    const confirmBtn = dialog.querySelector('.confirm');
    const newConfirm = confirmBtn.cloneNode(true);
    confirmBtn.parentNode.replaceChild(newConfirm, confirmBtn);

    newConfirm.onclick = () => {
        item.event = eventSelect.value;
        item.args = argsInput.value;
        dialog.close();
        renderKpmList();
    };

    const cancelBtn = dialog.querySelector('.cancel');
    cancelBtn.onclick = () => dialog.close();

    dialog.show();
}

async function embedKPM() {
    const embedBtn = document.getElementById('embed');
    const startBtn = document.getElementById('start');
    handleFileUpload('.kpm', 'kpm-embed-list', async (files, progress, signal) => {
        embedBtn.disabled = true;
        startBtn.disabled = true;
        const existingNames = new Set([
            ...existedExtras.map(item => item.name),
            ...newExtras.map(item => item.name),
        ]);
        let currentEmbeddedCount = existedExtras.length + newExtras.length;
        const stamp = Date.now();

        try {
            const { results, succeeded, failed, aborted } = await processKpmBatch(files, {
                accept: '.kpm',
                signal,
                onFileStart(file, idx, total) {
                    progress.setFile(file.name, idx, total);
                },
                async processFile(file, idx) {
                    const rand = Math.random().toString(36).slice(2, 8);
                    const randName = `embed_${stamp}_${idx}_${rand}.kpm`;
                    const tmpPath = `${modDir}/tmp/${randName}`;

                    try {
                        await uploadFile(file, tmpPath, percent => progress.setProgress(percent), signal);
                    } catch (err) {
                        await exec(`rm -f ${escapeShell(tmpPath)}`);
                        throw err;
                    }

                    const result = await exec(`kptools -l -M ${escapeShell(randName)}`, {
                        cwd: `${modDir}/tmp`,
                        env: { PATH: `${modDir}/bin:$PATH` }
                    });

                    if (result.errno) {
                        await exec(`rm -f ${escapeShell(tmpPath)}`);
                        return {
                            ok: false,
                            reason: 'invalid_kpm',
                            message: getString('msg_invalid_kpm_file'),
                        };
                    }

                    const ini = parseIni(result.stdout);
                    const validation = validateKpmMetadata(ini.kpm, {
                        mode: 'embed',
                        existingNames,
                        currentEmbeddedCount,
                        maxEmbeddedCount: EXTRA_ITEM_MAX_NUM,
                    });

                    if (!validation.ok) {
                        await exec(`rm -f ${escapeShell(tmpPath)}`);
                        return {
                            ok: false,
                            name: ini.kpm?.name && ini.kpm.name !== '(null)' ? ini.kpm.name : undefined,
                            reason: validation.reason,
                            message: validation.message,
                        };
                    }

                    existingNames.add(validation.name);
                    currentEmbeddedCount += 1;
                    newExtras.push({
                        type: 'KPM',
                        name: validation.name,
                        event: 'pre-kernel-init', // default
                        args: '',
                        version: validation.version,
                        license: ini.kpm.license,
                        author: ini.kpm.author,
                        description: ini.kpm.description,
                        abi: ini.kpm.abi || '',
                        fileName: randName,
                        isNew: true
                    });

                    return {
                        ok: true,
                        name: validation.name,
                        fileName: file.name,
                    };
                },
            });

            if (succeeded.length > 0) {
                renderKpmList();
            }

            if (aborted) {
                toast(getString('msg_upload_cancelled'));
            } else if (results.length === 1 && failed.length === 1) {
                toast(failed[0].message || getString('msg_invalid_kpm_file'));
            } else if (results.length > 1 || failed.length > 0) {
                toast(getString('msg_batch_summary', String(succeeded.length), String(failed.length)));
                openBatchReportDialog(getString('title_batch_embed_result'), results);
            }
        } finally {
            embedBtn.disabled = false;
            startBtn.disabled = false;
        }
    }, { multiple: true });
}

function patch(type) {
    const terminal = document.querySelector('#patch-terminal');
    const pageContent = terminal.closest('.page-content');
    const flashToDevice = document.getElementById('flash-to-device');

    const onOutput = (data) => {
        terminal.innerHTML += `<div>${data}</div>`;
        pageContent.scrollTo({ top: pageContent.scrollHeight, behavior: 'smooth' });
    };

    if (!bootDev) {
        terminal.textContent = getString('msg_error_no_boot_image');
        return;
    }

    let args;
    if (type === "patch") {
        args = buildEmbedPatchArgs(bootDev, flashToDevice.selected, modDir, newExtras, existedExtras);
    } else {
        // Unpatch logic
        args = ['sh', `${modDir}/patch/boot_unpatch.sh`, bootDev];
    }

    const process = spawn(
        `busybox`,
        args,
        {
            cwd: `${modDir}/tmp`,
            env: {
                PATH: `${modDir}/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH`,
                ASH_STANDALONE: '1'
            }
        }
    );
    process.stdout.on('data', onOutput);
    process.stderr.on('data', onOutput);
    process.on('exit', (code) => {
        if (code === 0) {
            onOutput(getString('msg_patch_reboot_kpm_note'));
            document.getElementById('reboot-fab').classList.remove('hide');
            bootSlot = '';
            bootDev = '';
            kimgInfo = { banner: '', patched: false, kpver: '' };
            newExtras = [];
        }
        exec(`rm -rf ${modDir}/tmp`);
    });
}

export { getKpimgInfo, getStagedKpimgVersion, classifyBackendDiff, extractAndParseBootimg, getInstalledVersion, patch, embedKPM }
