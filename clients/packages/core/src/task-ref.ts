/** The address a Task's reads and writes use, including Tasks in isolated Groups. */
export type TaskRef = {
  readonly groupId: string;
  readonly conversationId: string;
};

/** Older transcript references can omit the Group of a Task created in the source Group. */
export function resolveTaskRef(
  { groupId, conversationId }: { groupId?: string | undefined; conversationId: string },
  sourceGroupId: string
): TaskRef {
  return { groupId: groupId ?? sourceGroupId, conversationId };
}
