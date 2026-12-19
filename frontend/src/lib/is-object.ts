/** Narrows an unknown value (parsed JSON, a postMessage payload) to a
 *  non-null object, so its fields can be read with `Reflect.get`. */
export function isObject(v: unknown): v is object {
	return typeof v === "object" && v !== null;
}
