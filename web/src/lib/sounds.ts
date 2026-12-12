// The scratch bank's sounds, kept in seyir's scratch folder.
/** Into the bank; why the last failed, if one did. */
export async function addSounds(files: Iterable<File>): Promise<string> {
  let failed = '';
  for (const f of files) {
    const r = await fetch(`/api/sounds?name=${encodeURIComponent(f.name)}`, { method: 'POST', body: f }).catch(() => null);
    if (!r?.ok) failed = r ? await r.text() : 'seyir is not answering';
  }
  return failed;
}

export const forgetSound = (slot: number) => fetch('/api/sounds/forget', { method: 'POST', body: JSON.stringify({ slot }) }).catch(() => null);
