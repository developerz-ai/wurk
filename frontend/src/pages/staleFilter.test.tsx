import { describe, it, expect, vi, afterEach } from 'vitest';
import { screen, fireEvent, waitFor } from '@solidjs/testing-library';
import Dead from './Dead';
import Scheduled from './Scheduled';
import { t } from '../i18n';
import { renderPage, stubFetch } from '../test-page';

const row = { jid: 'j1', klass: 'Job1', args: [1], error_class: 'E', error_message: 'm', at: 1, score: 1 };
const listing = (filtered_total: number) => ({ total: 500, page: 0, count: 25, entries: [row], filtered_total, filtered_total_exact: true });

afterEach(() => vi.unstubAllGlobals());

// The rows and the count of the old filter stay on screen until the new ones
// arrive; an action then would ask about 60 jobs and reach 120. Retries has the
// same test beside its other sweeps.
describe.each([
  ['/dead', Dead],
  ['/scheduled', Scheduled],
] as const)('a new filter still loading on %s', (path, page) => {
  it('leaves no action to click', async () => {
    let answer: (body: unknown) => void = () => {};
    stubFetch((url) => (url.searchParams.get('substr') === 'beta' ? new Promise((resolve) => (answer = resolve)) : listing(60)));
    renderPage(`${path}?substr=alpha`, path, page);
    const remove = () => screen.getByRole('button', { name: `${t('actions.delete')} ${t('actions.matching_suffix')}` });
    await waitFor(() => expect(remove()).not.toBeDisabled());

    fireEvent.input(screen.getByRole('searchbox'), { target: { value: 'beta' } });
    await waitFor(() => expect(remove()).toBeDisabled());
    answer(listing(120));
    await waitFor(() => expect(remove()).not.toBeDisabled());
  });
});
