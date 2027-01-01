import { createMDX } from 'fumadocs-mdx/next';

const withMDX = createMDX();

const basePath = (process.env.NEXT_PUBLIC_BASE_PATH || '').replace(/\/$/, '');

/** @type {import('next').NextConfig} */
const config = {
  // next dev would otherwise write its own docs/AGENTS.md
  agentRules: false,
  experimental: { agentUpgrade: false },
  output: 'export',
  trailingSlash: true,
  ...(basePath ? { basePath } : {}),
  reactStrictMode: true,
  images: { unoptimized: true },
};

export default withMDX(config);
