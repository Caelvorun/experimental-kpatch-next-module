export const MAX_SUPPORTED_KPM_ABI = 1;
export const EXTRA_ITEM_MAX_NUM = 32;
export const EXTRA_NAME_MAX_BYTES = 31;
export const KPM_VERSION_MAX_LEN = 31;

export function isValidKpmModuleName(name) {
    return typeof name === 'string' && name.length > 0 && name.length < 128 &&
        name !== '.' && name !== '..' && name !== '(null)' &&
        !/[\\/\x00-\x1f\x7f]/.test(name);
}

export function getUtf8ByteLength(str) {
    if (typeof TextEncoder !== 'undefined') {
        return new TextEncoder().encode(String(str)).length;
    }
    return Buffer.byteLength(String(str), 'utf8');
}

export function parseKpmAbi(abi) {
    const trimmed = typeof abi === 'string' ? abi.trim() : '';
    if (trimmed === '') {
        return { valid: true, numeric: 0, value: '', label: 'legacy' };
    }
    if (/^(0|[1-9][0-9]{0,8})$/.test(trimmed)) {
        return { valid: true, numeric: Number(trimmed), value: trimmed, label: `ABI ${trimmed}` };
    }
    return { valid: false, numeric: null, value: trimmed, label: 'unknown' };
}

export function validateKpmMetadata(info, options = {}) {
    const {
        mode = 'load',
        existingNames = null,
        maxSupportedAbi = MAX_SUPPORTED_KPM_ABI,
        currentEmbeddedCount = 0,
        maxEmbeddedCount = EXTRA_ITEM_MAX_NUM,
    } = options;

    if (!info || typeof info !== 'object') {
        return {
            ok: false,
            reason: 'invalid_kpm',
            message: 'Invalid KPM file or missing .kpm.info metadata',
        };
    }

    const name = typeof info.name === 'string' ? info.name.trim() : '';
    if (!isValidKpmModuleName(name)) {
        return {
            ok: false,
            reason: 'invalid_name',
            message: 'Invalid or missing KPM module name',
        };
    }

    if (mode === 'embed' && getUtf8ByteLength(name) > EXTRA_NAME_MAX_BYTES) {
        return {
            ok: false,
            reason: 'name_too_long',
            message: `Embedded KPM name exceeds ${EXTRA_NAME_MAX_BYTES} bytes (${name})`,
        };
    }

    const version = typeof info.version === 'string' ? info.version.trim() : '';
    if (!version || version === '(null)' || version.length > KPM_VERSION_MAX_LEN || /[\x00-\x1f\x7f]/.test(version)) {
        return {
            ok: false,
            reason: 'invalid_version',
            message: `Invalid or missing KPM version (${version || 'empty'})`,
        };
    }

    const abi = parseKpmAbi(info.abi);
    if (!abi.valid) {
        return {
            ok: false,
            reason: 'invalid_abi',
            message: `Invalid KPM ABI declaration: ${abi.value}`,
        };
    }
    if (abi.numeric > maxSupportedAbi) {
        return {
            ok: false,
            reason: 'unsupported_abi',
            message: `Incompatible KPM ABI ${abi.numeric} (max supported: ${maxSupportedAbi})`,
        };
    }

    if (existingNames && existingNames.has(name)) {
        return {
            ok: false,
            reason: 'duplicate_name',
            message: `Duplicate KPM module: ${name}`,
        };
    }

    if (mode === 'embed' && currentEmbeddedCount >= maxEmbeddedCount) {
        return {
            ok: false,
            reason: 'embed_limit_exceeded',
            message: `Embedded KPM limit reached (${maxEmbeddedCount})`,
        };
    }

    return {
        ok: true,
        name,
        version,
        abi,
    };
}

export async function processKpmBatch(files, options = {}) {
    const {
        accept = '.kpm',
        processFile,
        onFileStart,
        onFileDone,
        signal,
    } = options;

    const list = Array.from(files || []);
    const results = [];
    let aborted = false;

    for (let i = 0; i < list.length; i++) {
        if (signal?.aborted) {
            aborted = true;
            break;
        }

        const file = list[i];
        const fileName = file?.name || `file_${i + 1}`;
        if (onFileStart) onFileStart(file, i, list.length);

        if (accept && !fileName.toLowerCase().endsWith(accept.toLowerCase())) {
            const entry = {
                file,
                fileName,
                ok: false,
                reason: 'invalid_extension',
                message: `Expected ${accept} file`,
            };
            results.push(entry);
            if (onFileDone) onFileDone(entry, i, list.length);
            continue;
        }

        try {
            const outcome = await processFile(file, i, list.length);
            const entry = Object.assign({ file, fileName }, outcome);
            results.push(entry);
            if (onFileDone) onFileDone(entry, i, list.length);
        } catch (err) {
            if (err && err.name === 'AbortError') {
                aborted = true;
                break;
            }
            const entry = {
                file,
                fileName,
                ok: false,
                reason: 'error',
                message: err?.message || String(err),
            };
            results.push(entry);
            if (onFileDone) onFileDone(entry, i, list.length);
        }
    }

    const succeeded = results.filter(item => item.ok);
    const failed = results.filter(item => !item.ok);
    return { results, succeeded, failed, aborted };
}

export function buildEmbedPatchArgs(bootDev, flashToDevice, modDir, newExtras = [], existedExtras = []) {
    const args = [
        'sh',
        `${modDir}/patch/boot_patch.sh`,
        bootDev,
        flashToDevice ? 'true' : 'false',
    ];

    newExtras.forEach(extra => {
        args.push('-M', `${modDir}/tmp/${extra.fileName}`);
        if (extra.args) args.push('-A', extra.args);
        if (extra.event) args.push('-V', extra.event);
        args.push('-T', 'kpm');
    });

    existedExtras.forEach(extra => {
        args.push('-E', extra.name);
        if (extra.args) args.push('-A', extra.args);
        if (extra.event) args.push('-V', extra.event);
        args.push('-T', 'kpm');
    });

    return args;
}

export function formatBatchItemLine(item) {
    const label = item.name && item.name !== item.fileName
        ? `${item.name} (${item.fileName})`
        : (item.name || item.fileName || 'unknown');
    if (item.ok) {
        return `✓ ${label}`;
    }
    return `✗ ${label}: ${item.message || item.reason || 'failed'}`;
}
