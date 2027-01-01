import Link from 'next/link';
import { commands } from '@/lib/generated-commands';

export function CommandCatalog() {
  return (
    <details className="command-catalog not-prose">
      <summary className="command-catalog-summary">
        <span className="command-catalog-title">
          <svg
            aria-hidden="true"
            className="command-catalog-chevron"
            viewBox="0 0 16 16"
            width="16"
            height="16"
            fill="none"
          >
            <path
              d="M6 3.5L10.5 8L6 12.5"
              stroke="currentColor"
              strokeWidth="1.75"
              strokeLinecap="round"
              strokeLinejoin="round"
            />
          </svg>
          <span>All {commands.length} commands at a glance</span>
        </span>
        <span className="command-catalog-count">{commands.length}</span>
      </summary>
      <div className="command-catalog-grid">
        {commands.map((command) => (
          <Link key={command.name} href={command.href} className="command-catalog-item">
            <code className="command-catalog-name">/{command.name}</code>
            <span className="command-catalog-desc">{command.description}</span>
          </Link>
        ))}
      </div>
    </details>
  );
}
