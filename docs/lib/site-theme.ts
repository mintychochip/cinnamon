import config from '@/theme.json';
import { basePath } from './shared';
import { resolveTheme } from './theme';

export const theme = resolveTheme(config, basePath);
