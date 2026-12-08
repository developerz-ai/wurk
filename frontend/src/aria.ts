// Solid 2's JSX types take ARIA state as the strings "true" | "false", not a boolean.
export const ariaBool = (value: boolean): 'true' | 'false' => (value ? 'true' : 'false');
