'use client';
import SearchDialog from '@/components/search';
import { RootProvider } from 'fumadocs-ui/provider/next';
import { type ReactNode } from 'react';

interface ProviderProps {
  appearance: 'system' | 'light' | 'dark';
  toggle: boolean;
  children: ReactNode;
}

export function Provider({ appearance, toggle, children }: ProviderProps) {
  return (
    <RootProvider
      search={{ SearchDialog }}
      theme={{
        defaultTheme: appearance,
        // Without a switch, a choice saved earlier must not stick.
        ...(toggle ? {} : { forcedTheme: appearance === 'system' ? undefined : appearance, storageKey: 'docs-theme-fixed', hotKey: false }),
      }}
    >
      {children}
    </RootProvider>
  );
}
