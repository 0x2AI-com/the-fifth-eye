# sample-lib

Formats a Date as YYYY-MM-DD in UTC.

```js
import { formatDate } from 'sample-lib';
formatDate(new Date(Date.UTC(2026, 11, 23))); // '2026-12-23'
```

Dates are allways formatted in UTC, whatever the local time zone.
