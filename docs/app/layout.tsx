import type { Metadata } from 'next';
import type { ReactNode } from 'react';
import { DocsLayout } from 'fumadocs-ui/layouts/docs';
import { Provider } from '@/components/provider';
import { baseOptions } from '@/lib/layout.shared';
import { source } from '@/lib/source';
import { theme } from '@/lib/site-theme';
import './global.css';

export const metadata: Metadata = {
  title: { default: `${theme.name} docs`, template: `%s | ${theme.name} docs` },
  icons: { icon: theme.favicon },
  description: 'Documentation for Cinnamon, a fast coding agent for your terminal written in Zig.',
};

export default function Layout({ children }: { children: ReactNode }) {
  return (
    <html lang="en" suppressHydrationWarning>
      <head>
        <style id="docs-theme" dangerouslySetInnerHTML={{ __html: theme.css }} />
      </head>
      <body className="flex min-h-screen flex-col">
        <Provider appearance={theme.appearance} toggle={theme.toggle}>
          <DocsLayout tree={source.getPageTree()} {...baseOptions()}>
            {children}
          </DocsLayout>
        </Provider>
      </body>
    </html>
  );
}
