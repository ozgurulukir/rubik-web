(() => {
  const root = document.documentElement;
  const storageKey = 'rubik-web-theme';

  const currentTheme = () =>
    root.getAttribute('data-theme') ||
    (window.matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark');

  const setTheme = (theme) => {
    root.setAttribute('data-theme', theme);
    try {
      localStorage.setItem(storageKey, theme);
    } catch (_) {}
  };

  // Only persist an explicit user choice; otherwise keep following prefers-color-scheme.
  if (root.hasAttribute('data-theme')) {
    setTheme(root.getAttribute('data-theme'));
  }

  document.querySelector('.theme-toggle')?.addEventListener('click', () => {
    setTheme(currentTheme() === 'dark' ? 'light' : 'dark');
  });

  const sidebar = document.getElementById('docs-sidebar');
  const backdrop = document.querySelector('.sidebar-backdrop');
  const menuToggle = document.querySelector('.menu-toggle');

  const setMenu = (open) => {
    if (!sidebar || !backdrop || !menuToggle) return;
    sidebar.classList.toggle('is-open', open);
    backdrop.hidden = !open;
    menuToggle.setAttribute('aria-expanded', String(open));
    document.body.style.overflow = open ? 'hidden' : '';
  };

  menuToggle?.addEventListener('click', () => {
    setMenu(!sidebar.classList.contains('is-open'));
  });
  backdrop?.addEventListener('click', () => setMenu(false));
  document.querySelector('.sidebar-close')?.addEventListener('click', () => setMenu(false));
  sidebar?.querySelectorAll('a').forEach((link) => {
    link.addEventListener('click', () => setMenu(false));
  });
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') setMenu(false);
  });

  document.querySelectorAll('.copy-btn').forEach((button) => {
    button.addEventListener('click', async () => {
      const target = document.getElementById(button.dataset.copyTarget);
      if (!target) return;
      try {
        await navigator.clipboard.writeText(target.textContent.trim());
        const previous = button.textContent;
        button.textContent = 'Copied';
        setTimeout(() => { button.textContent = previous; }, 1500);
      } catch (_) {
        button.textContent = 'Copy failed';
      }
    });
  });
})();
