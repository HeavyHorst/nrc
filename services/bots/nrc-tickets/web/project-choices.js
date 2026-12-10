for (const select of document.querySelectorAll('select[data-choices]')) {
  const details = select.closest('details');
  const groups = select.dataset.choices === 'groups';
  const more = document.createElement('button');
  more.type = 'button';
  let cursor = '', started = false;
  const seen = new Set(Array.from(select.options, option => option.value));
  async function load() {
    started = true;
    more.disabled = true;
    try {
      const query = new URLSearchParams({auswahl: select.dataset.choices, nach: cursor});
      const response = await fetch(`?${query}`, {redirect: 'error'});
      if (!response.ok) throw new Error();
      const page = await response.json();
      for (const item of (groups ? page.groups : page.people) || []) {
        const key = groups ? item.id : item.key;
        if (seen.has(key)) continue;
        select.add(new Option(groups ? item.title : item.name, key));
        seen.add(key);
      }
      cursor = page.cursor || '';
      if (cursor) select.closest('label').after(more);
      else more.remove();
      more.textContent = groups ? 'Weitere Gruppen laden' : 'Weitere Personen laden';
    } catch {
      select.closest('label').after(more);
      more.textContent = groups ? 'Gruppen erneut laden' : 'Personen erneut laden';
    } finally {
      more.disabled = false;
    }
  }
  more.addEventListener('click', load);
  details.addEventListener('toggle', () => { if (details.open && !started) load(); });
  if (details.open) load();
}
for (const button of document.querySelectorAll('button[name="picker"][value="open"]')) button.remove();
