function bytes(base64) {
  const text = atob(base64);
  const out = new Uint8Array(text.length);
  for (let i = 0; i < text.length; i++) out[i] = text.charCodeAt(i);
  return out;
}

/**
 * Have WebKit ask the app for the files, as when the user taps the field: the app hands over paths, so
 * a file of any size goes in without passing through memory. `showPicker` sends no click, so a page
 * that answers clicks on its field with a menu of its own stays out of it. Only an unavailable picker may fall back to bytes.
 */
function pick(field) {
  // A folder field expects a folder.
  if (field.webkitdirectory) return 'cancel';
  // The same files again would be no change, and the page would hear nothing.
  field.value = '';
  return new Promise((resolve) => {
    const done = (event) => {
      clearTimeout(timer);
      field.removeEventListener('change', done);
      field.removeEventListener('cancel', done);
      resolve(event?.type ?? 'unavailable');
    };
    const timer = setTimeout(done, 5000);
    field.addEventListener('change', done);
    field.addEventListener('cancel', done);
    try {
      field.showPicker();
    } catch {
      done();
    }
  });
}

// The isolated world gets one short-lived ticket per native upload. A
// stale operation must neither attach files nor delete a newer transfer.
export function createUploads(fileField, act) {
  let current;
  function dropUpload(ticket) {
    if (current?.ticket === ticket) current = undefined;
  }
  function valid(ticket) {
    return current && current.ticket === ticket && current.field.isConnected && !current.field.disabled
      && !current.field.webkitdirectory && (current.count === 1 || current.field.multiple)
      && current.field === fileField(current.index);
  }
  function beginUpload(index, ticket, count) {
    current = undefined;
    const field = fileField(index);
    if (!field || !ticket || !Number.isSafeInteger(count) || count <= 0) return false;
    current = { ticket, index, count, field, staged: [], total: 0 };
    if (valid(ticket)) return true;
    dropUpload(ticket);
    return false;
  }
  function stage(ticket, n, data) {
    if (!valid(ticket) || !Number.isSafeInteger(n) || n < 0 || n >= current.count ||
        typeof data !== 'string' || data.length > 4_000_000) {
      dropUpload(ticket);
      return false;
    }
    const part = bytes(data);
    current.total += part.byteLength;
    if (current.total > 100_000_000) { dropUpload(ticket); return false; }
    (current.staged[n] ??= []).push(new Blob([part]));
    return true;
  }

  const changed = { success: false, message: 'The page or file changed. Read the page again before uploading.' };
  function upload(ticket, files, picker) {
    if (!valid(ticket) || current.count !== files.length) { dropUpload(ticket); return changed; }
    const { field, index, staged } = current;
    return act('upload', { index }, async () => {
      let retry = false;
      try {
        if (!valid(ticket)) return changed;
        if (picker) {
          const picked = await pick(field);
          if (picked !== 'change') {
            retry = picked === 'unavailable' && valid(ticket);
            return retry ? { success: false, unpicked: true, message: '' } : changed;
          }
          if (!valid(ticket) || field.files.length !== files.length || files.some((file, n) =>
            field.files[n].name !== file.name || field.files[n].size !== file.size)) return changed;
        } else {
          const transfer = new DataTransfer();
          files.forEach((file, n) => transfer.items.add(new File(staged[n] ?? [], file.name, { type: file.type })));
          if (transfer.files.length !== files.length || files.some((file, n) => transfer.files[n].size !== file.size)) return changed;
          field.files = transfer.files;
          field.dispatchEvent(new Event('input', { bubbles: true }));
          field.dispatchEvent(new Event('change', { bubbles: true }));
        }
        return { success: true, message: 'Put ' + files.map((file) => file.name).join(', ') + ' into the file field.' };
      } finally {
        if (!retry) dropUpload(ticket);
      }
    });
  }

  return { beginUpload, stage, upload, dropUpload };
}
