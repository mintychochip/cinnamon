import type { BaseLayoutProps } from 'fumadocs-ui/layouts/shared';
import { gitConfig } from './shared';
import { theme } from './site-theme';

function Brand() {
  return (
    <span className="brand">
      {theme.logo ? (
        <>
          <img src={theme.logo.light} alt="" className="dark:hidden" />
          <img src={theme.logo.dark} alt="" className="hidden dark:block" />
        </>
      ) : (
        <svg aria-hidden="true" viewBox="0 0 24 24" width="22" height="22" fill="none">
          <rect width="24" height="24" rx="6" fill="currentColor" />
          <path
            d="M6.5 8l4 4-4 4M12.5 16.5h5"
            stroke="var(--color-fd-primary-foreground)"
            strokeWidth="2.2"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        </svg>
      )}
      <span>
        {theme.name} <span className="brand-suffix">docs</span>
      </span>
    </span>
  );
}

export function baseOptions(): BaseLayoutProps {
  return {
    nav: { title: <Brand /> },
    links: theme.links.map((link) => ({ ...link, external: link.url.startsWith('http') })),
    themeSwitch: { enabled: theme.toggle },
    githubUrl: `https://github.com/${gitConfig.user}/${gitConfig.repo}`,
  };
}
