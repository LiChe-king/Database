'use strict';

for (const bar of document.querySelectorAll('.switch')) {
  const buttons = bar.querySelectorAll('[data-mode]');
  for (const button of buttons) {
    button.addEventListener('click', () => {
      for (const item of buttons) item.setAttribute('aria-pressed', item === button);
      for (const panel of bar.parentElement.querySelectorAll(':scope > [data-route]')) {
        panel.hidden = panel.dataset.route !== button.dataset.mode;
      }
    });
  }
}

for (const form of document.querySelectorAll('.route-search')) {
  const {names, routes} = JSON.parse(form.querySelector('script').textContent);
  const {origin, dest} = form.elements;
  origin.addEventListener('change', () => {
    const last = Number(dest.value);
    dest.replaceChildren(...routes[origin.value].map(id => new Option(names[id], id, false, id === last)));
  });
}

for (const dialog of document.querySelectorAll('dialog')) {
  dialog.querySelector('[data-close]').addEventListener('click', () => dialog.close());
  dialog.addEventListener('click', e => {
    if (e.target !== dialog) return;
    const box = dialog.getBoundingClientRect();
    if (e.clientX < box.left || e.clientX > box.right || e.clientY < box.top || e.clientY > box.bottom) dialog.close();
  });
  if (dialog.id === 'signin') {
    dialog.addEventListener('close', () => history.replaceState(null, '', '/'));
    dialog.showModal();
  } else if (dialog.hasAttribute('data-auto')) {
    dialog.showModal();
  }
}

for (const button of document.querySelectorAll('[data-open]')) {
  button.addEventListener('click', () => document.getElementById(button.dataset.open).showModal());
}

for (const form of document.querySelectorAll('.purchase')) {
  if (!form.elements.namedItem('children')) continue;
  const kind = form.elements.kind, children = form.elements.namedItem('children');
  const sync = () => {
    children.options[1].disabled = kind.value !== '1';
    if (kind.value !== '1') children.value = '0';
  };
  kind.addEventListener('change', sync);
  sync();
}

const available = document.getElementById('only-available');
if (available) {
  const filter = () => {
    for (const row of document.querySelectorAll('.results .sold')) row.hidden = available.checked;
    document.getElementById('no-available').hidden = !!document.querySelector('.results tbody:not([hidden])');
  };
  available.addEventListener('change', filter);
  filter();
}

for (const input of document.querySelectorAll('[data-filter]')) {
  const target = input.dataset.filter;
  const rows = document.querySelectorAll('#' + target + ' tbody tr');
  const empty = document.querySelector('[data-empty="' + target + '"]');
  function filterTable() {
    const keyword = input.value.trim().toLowerCase();
    let count = 0;
    for (const row of rows) {
      row.hidden = !row.textContent.toLowerCase().includes(keyword) &&
        !Array.from(row.querySelectorAll('input:not([type="hidden"])')).some(
          input => input.value.toLowerCase().includes(keyword)
        );
      if (!row.hidden) count++;
    }
    if (empty) empty.hidden = count > 0;
  }
  input.addEventListener('input', filterTable);
  filterTable();
}

for (const form of document.querySelectorAll('form[data-confirm]')) {
  form.addEventListener('submit', e => {
    const choice = form.querySelector('select[name="target"]')?.selectedOptions[0];
    if (!window.confirm(form.dataset.confirm + (choice ? '\n' + choice.textContent : ''))) e.preventDefault();
  });
}
