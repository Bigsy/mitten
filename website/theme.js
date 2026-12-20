// Apply a saved choice before the stylesheets load, including when opened from disk.
(() => {
  const root = document.documentElement;
  const key = 'mitten.theme';
  try {
    if (localStorage.getItem(key) === 'light') root.dataset.theme = 'light';
  } catch {
    // Some browsers restrict storage for local files.
  }

  document.addEventListener('DOMContentLoaded', () => {
    const button = document.getElementById('theme');
    function updateLabel() {
      const next = root.dataset.theme === 'dark' ? 'light' : 'dark';
      button.title = `Switch to ${next} mode`;
      button.setAttribute('aria-label', button.title);
    }
    updateLabel();
    button.hidden = false;
    button.addEventListener('click', () => {
      root.dataset.theme = root.dataset.theme === 'dark' ? 'light' : 'dark';
      updateLabel();
      try {
        localStorage.setItem(key, root.dataset.theme);
      } catch {
        // The switch still works for this visit.
      }
    });
  });
})();
